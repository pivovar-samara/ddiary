//
//  SyncWithGoogleUseCase.swift
//  DDiary
//
//  Created by Ilia Khokhlov on 16.12.25.
//

import Foundation

enum GoogleSyncLifecyclePhase: String, Sendable {
    case started
    case progress
    case finished
}

enum GoogleSyncLifecycleUserInfoKey: String {
    case phase
    case pendingCount
    case failedCount
    case lastSyncAt
}

extension Notification.Name {
    nonisolated static let googleSyncLifecycleChanged = Notification.Name("GoogleSyncLifecycleChanged")
}

/// Sync bookkeeping shared by both measurement models.
private protocol GoogleSyncableMeasurement: AnyObject {
    var googleSyncStatus: GoogleSyncStatus { get set }
    var googleLastError: String? { get set }
    var googleLastSyncAt: Date? { get set }
}

extension BPMeasurement: GoogleSyncableMeasurement {}
extension GlucoseMeasurement: GoogleSyncableMeasurement {}

@MainActor
final class SyncWithGoogleUseCase {
    private struct SyncStatusSnapshot {
        var pendingCount: Int
        var failedCount: Int
        var lastSyncAt: Date?

        mutating func updateCounts(from unsent: UnsentMeasurements) {
            let statuses = unsent.bp.map(\.googleSyncStatus) + unsent.glucose.map(\.googleSyncStatus)
            pendingCount = statuses.filter { $0 == .pending }.count
            failedCount = statuses.filter { $0 == .failed }.count
        }

        mutating func applyTransition(from previous: GoogleSyncStatus, to current: GoogleSyncStatus, syncedAt: Date) {
            switch previous {
            case .pending:
                pendingCount = max(0, pendingCount - 1)
            case .failed:
                failedCount = max(0, failedCount - 1)
            case .success:
                break
            }

            switch current {
            case .pending:
                pendingCount += 1
            case .failed:
                failedCount += 1
            case .success:
                break
            }

            if let existingLastSyncAt = lastSyncAt {
                lastSyncAt = max(existingLastSyncAt, syncedAt)
            } else {
                lastSyncAt = syncedAt
            }
        }
    }

    private struct UnsentMeasurements {
        let bp: [BPMeasurement]
        let glucose: [GlucoseMeasurement]

        var isEmpty: Bool { bp.isEmpty && glucose.isEmpty }

        func hasRecords(excluding ids: Set<UUID>) -> Bool {
            bp.contains { !ids.contains($0.id) } || glucose.contains { !ids.contains($0.id) }
        }
    }

    /// The integration stopped pointing at the spreadsheet a pass is uploading to.
    private struct SpreadsheetChangedError: Error {}

    /// State carried across the passes of a single sync run.
    private struct SyncRun {
        /// Spreadsheet targeted by the latest pass.
        var spreadsheetId: String?
        /// Records that failed in this run; they are not sent again until the next one.
        var failedIDs: Set<UUID> = []
        var successCount = 0
        var failureCount = 0
        var snapshot: SyncStatusSnapshot?
    }

    private let googleIntegrationRepository: any GoogleIntegrationRepository
    private let measurementsRepository: any MeasurementsRepository
    private let analyticsRepository: any AnalyticsRepository
    private let googleSheetsClient: any GoogleSheetsClient
    private var isSyncInProgress = false
    private var isFollowUpPassRequested = false

    init(
        googleIntegrationRepository: any GoogleIntegrationRepository,
        measurementsRepository: any MeasurementsRepository,
        analyticsRepository: any AnalyticsRepository,
        googleSheetsClient: any GoogleSheetsClient
    ) {
        self.googleIntegrationRepository = googleIntegrationRepository
        self.measurementsRepository = measurementsRepository
        self.analyticsRepository = analyticsRepository
        self.googleSheetsClient = googleSheetsClient
    }

    /// Push pending/failed measurements to Google Sheets and update their sync status.
    func execute() async { await syncPendingMeasurements() }

    /// Schedule a best-effort sync trigger that runs only when Google is connected.
    /// This keeps value save flows fast while still starting sync immediately.
    func scheduleSyncIfConnected() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.syncPendingMeasurementsIfConnected()
        }
    }

    /// Attempt sync only when there is something to send and the integration is connected
    /// with required credentials. No analytics failure is logged when integration is not connected.
    func syncPendingMeasurementsIfConnected() async {
        do {
            // Checked first so that launch and activation do nothing at all when everything is sent.
            guard try await !fetchUnsentMeasurements().isEmpty else { return }
            guard try await hasConnectedIntegration() else {
                log("Auto-sync skipped: integration not connected")
                return
            }
            await syncPendingMeasurements()
        } catch {
            log("Auto-sync preflight failed: \(error)")
        }
    }

    /// Push pending/failed measurements to Google Sheets and update their sync status.
    ///
    /// Records added or edited while the run is uploading are sent by a further pass of the same run.
    /// A call made while a run is in progress returns immediately and is served by that run.
    func syncPendingMeasurements() async {
        guard !isSyncInProgress else {
            isFollowUpPassRequested = true
            log("Sync already in progress; follow-up requested")
            return
        }

        isSyncInProgress = true
        var run = SyncRun()
        publishLifecycle(.started, snapshot: nil)
        log("Starting sync")

        var needsAnotherPass = true
        while needsAnotherPass {
            isFollowUpPassRequested = false
            let isPassCompleted = await performSyncPass(&run)
            let unsent = try? await fetchUnsentMeasurements()
            if let unsent {
                run.snapshot?.updateCounts(from: unsent)
            }
            // A completed pass leaves work only if records were added or edited meanwhile.
            // An aborted one is retried only if somebody asked for sync while it was running.
            needsAnotherPass = isPassCompleted
                ? unsent?.hasRecords(excluding: run.failedIDs) == true
                : isFollowUpPassRequested
        }

        // Released before the analytics calls: a request arriving during them must start a new run.
        isSyncInProgress = false
        publishLifecycle(.finished, snapshot: run.snapshot)

        if run.successCount > 0 {
            await analyticsRepository.logGoogleSyncSuccess()
        }
        if run.failureCount > 0 {
            await analyticsRepository.logGoogleSyncFailure(reason: "row_sync_failed")
        }
        if run.successCount > 0 || run.failureCount > 0 {
            await analyticsRepository.logGoogleSyncFinished(
                successCount: run.successCount,
                failureCount: run.failureCount
            )
        }
    }

    /// Check credentials and upload every unsent record that has not failed in this run.
    /// Returns `false` when the pass was aborted by a problem not tied to a single record,
    /// including a change of spreadsheet while the pass was uploading.
    private func performSyncPass(_ run: inout SyncRun) async -> Bool {
        do {
            let integration = try await googleIntegrationRepository.getOrCreate()
            let refreshToken = try await googleIntegrationRepository.getRefreshToken()
            log("Integration enabled=\(integration.isEnabled) spreadsheetId=\(integration.spreadsheetId ?? "nil") refreshToken=\(refreshToken != nil)")
            guard
                integration.isEnabled,
                let spreadsheetId = integration.spreadsheetId,
                let refreshToken = refreshToken
            else {
                log("Missing credentials or disabled; aborting")
                await analyticsRepository.logGoogleSyncFailure(reason: "Integration disabled or missing credentials")
                return false
            }

            // A failure against another spreadsheet says nothing about this one.
            if run.spreadsheetId != spreadsheetId {
                run.spreadsheetId = spreadsheetId
                run.failedIDs = []
            }

            let credentials = GoogleSheetsCredentials(
                spreadsheetId: spreadsheetId,
                refreshToken: refreshToken,
                googleUserId: integration.googleUserId
            )

            do {
                try await googleSheetsClient.ensureSheetsAndHeaders(credentials: credentials)
                log("Ensured sheets and headers")
            } catch {
                if isInvalidGrantError(error) {
                    await invalidateIntegrationDueToInvalidGrant(integration: integration)
                    await analyticsRepository.logGoogleSyncFailure(reason: "google_invalid_grant")
                    return false
                }
                log("Failed ensuring sheets/headers: \(error)")
                throw error
            }

            // Fetch pending/failed items
            let unsent = try await fetchUnsentMeasurements()
            log("Pending BP=\(unsent.bp.count) Glucose=\(unsent.glucose.count)")
            var snapshot = run.snapshot ?? SyncStatusSnapshot(pendingCount: 0, failedCount: 0, lastSyncAt: nil)
            snapshot.updateCounts(from: unsent)
            run.snapshot = snapshot
            publishLifecycle(.progress, snapshot: snapshot)

            // Ids are read up front: a record may be deleted while an earlier one is uploading,
            // and a deleted model must not be read.
            let bpQueue = unsent.bp
                .filter { !run.failedIDs.contains($0.id) }
                .sorted { $0.timestamp < $1.timestamp }
                .map { (id: $0.id, measurement: $0) }
            let glucoseQueue = unsent.glucose
                .filter { !run.failedIDs.contains($0.id) }
                .sorted { $0.timestamp < $1.timestamp }
                .map { (id: $0.id, measurement: $0) }

            // Sync BP
            for (id, measurement) in bpQueue {
                try await syncRecord(
                    measurement,
                    id: id,
                    run: &run,
                    spreadsheetId: spreadsheetId,
                    exists: { try await measurementsRepository.bpMeasurement(id: id) != nil },
                    makeRow: { m in
                        GoogleSheetsBPRow(
                            id: m.id,
                            timestamp: m.timestamp,
                            systolic: m.systolic,
                            diastolic: m.diastolic,
                            pulse: m.pulse,
                            comment: m.comment
                        )
                    },
                    upload: { try await googleSheetsClient.upsertBloodPressureRow($0, credentials: credentials) },
                    persist: { try await measurementsRepository.updateBP($0) }
                )
            }

            // Sync Glucose
            for (id, measurement) in glucoseQueue {
                try await syncRecord(
                    measurement,
                    id: id,
                    run: &run,
                    spreadsheetId: spreadsheetId,
                    exists: { try await measurementsRepository.glucoseMeasurement(id: id) != nil },
                    makeRow: { m in
                        GoogleSheetsGlucoseRow(
                            id: m.id,
                            timestamp: m.timestamp,
                            value: m.value,
                            unit: m.unit,
                            measurementType: m.measurementType,
                            mealSlot: m.mealSlot,
                            comment: m.comment
                        )
                    },
                    upload: { try await googleSheetsClient.upsertGlucoseRow($0, credentials: credentials) },
                    persist: { try await measurementsRepository.updateGlucose($0) }
                )
            }
            return true
        } catch is SpreadsheetChangedError {
            log("Spreadsheet changed during sync; pass aborted")
            return false
        } catch {
            log("Sync failed: \(error)")
            // Repository-level failure: surface as analytics failure; individual records remain unchanged.
            await analyticsRepository.logGoogleSyncFailure(reason: String(describing: error))
            return false
        }
    }

    /// Upload one record and store the outcome. The record may be edited or deleted during the upload,
    /// so the outcome is applied only if the record still holds the values that were sent.
    /// The user may also reconnect to another spreadsheet meanwhile; the outcome then says nothing
    /// about the new one, so it is dropped and `SpreadsheetChangedError` is thrown.
    private func syncRecord<Measurement: GoogleSyncableMeasurement, Row: Equatable>(
        _ measurement: Measurement,
        id: UUID,
        run: inout SyncRun,
        spreadsheetId: String,
        exists: () async throws -> Bool,
        makeRow: (Measurement) -> Row,
        upload: (Row) async throws -> Void,
        persist: (Measurement) async throws -> Void
    ) async throws {
        try await requireCurrentSpreadsheet(spreadsheetId)
        guard try await exists() else { return }

        let previousStatus = measurement.googleSyncStatus
        let sentRow = makeRow(measurement)
        // Stays `.success` for a record deleted during the upload: it no longer counts as unsent.
        var currentStatus = GoogleSyncStatus.success
        do {
            try await upload(sentRow)
            try await requireCurrentSpreadsheet(spreadsheetId)
            if try await exists() {
                // An edit leaves the status `.pending`, as it was before, so compare the values.
                measurement.googleSyncStatus = makeRow(measurement) == sentRow ? .success : .pending
                measurement.googleLastError = nil
                measurement.googleLastSyncAt = Date()
                try await persist(measurement)
                currentStatus = measurement.googleSyncStatus
            }
            log("Synced id=\(id.uuidString)")
            run.successCount += 1
        } catch let error as SpreadsheetChangedError {
            throw error
        } catch {
            try await requireCurrentSpreadsheet(spreadsheetId)
            if try await exists() {
                let isUnchanged = makeRow(measurement) == sentRow
                measurement.googleSyncStatus = isUnchanged ? .failed : .pending
                measurement.googleLastError = isUnchanged ? String(describing: error) : nil
                measurement.googleLastSyncAt = Date()
                try? await persist(measurement)
                currentStatus = measurement.googleSyncStatus
            }
            log("Sync failed id=\(id.uuidString) error=\(error)")
            run.failedIDs.insert(id)
            run.failureCount += 1
        }

        run.snapshot?.applyTransition(from: previousStatus, to: currentStatus, syncedAt: Date())
        publishLifecycle(.progress, snapshot: run.snapshot)
    }

    private func requireCurrentSpreadsheet(_ spreadsheetId: String) async throws {
        guard try await googleIntegrationRepository.getOrCreate().spreadsheetId == spreadsheetId else {
            throw SpreadsheetChangedError()
        }
    }

    private func fetchUnsentMeasurements() async throws -> UnsentMeasurements {
        UnsentMeasurements(
            bp: try await measurementsRepository.pendingOrFailedBPSync(),
            glucose: try await measurementsRepository.pendingOrFailedGlucoseSync()
        )
    }

    private func publishLifecycle(_ phase: GoogleSyncLifecyclePhase, snapshot: SyncStatusSnapshot?) {
        var userInfo: [AnyHashable: Any] = [GoogleSyncLifecycleUserInfoKey.phase.rawValue: phase.rawValue]
        if let snapshot {
            userInfo[GoogleSyncLifecycleUserInfoKey.pendingCount.rawValue] = snapshot.pendingCount
            userInfo[GoogleSyncLifecycleUserInfoKey.failedCount.rawValue] = snapshot.failedCount
            if let lastSyncAt = snapshot.lastSyncAt {
                userInfo[GoogleSyncLifecycleUserInfoKey.lastSyncAt.rawValue] = lastSyncAt
            }
        }

        NotificationCenter.default.post(
            name: .googleSyncLifecycleChanged,
            object: nil,
            userInfo: userInfo
        )
    }

    private func isInvalidGrantError(_ error: Error) -> Bool {
        guard case let GoogleSheetsClientError.httpError(statusCode, body) = error else {
            return false
        }
        guard statusCode == 400 else { return false }
        guard let body else { return false }
        return body.localizedCaseInsensitiveContains("invalid_grant")
    }

    private func invalidateIntegrationDueToInvalidGrant(integration: GoogleIntegration) async {
        integration.isEnabled = false
        do {
            try await googleIntegrationRepository.update(integration)
            try await googleIntegrationRepository.setRefreshToken(nil)
            log("Refresh token is invalid/revoked; integration disabled until reconnect")
        } catch {
            log("Failed to persist invalid token state: \(error)")
        }
    }

    private func log(_ message: String) {
        #if DEBUG
        print("[GoogleSync] \(message)")
        #endif
    }

    private func hasConnectedIntegration() async throws -> Bool {
        let integration = try await googleIntegrationRepository.getOrCreate()
        let refreshToken = try await googleIntegrationRepository.getRefreshToken()
        return integration.isEnabled
            && integration.spreadsheetId != nil
            && refreshToken != nil
    }
}
