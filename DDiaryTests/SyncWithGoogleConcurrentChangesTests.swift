//
//  SyncWithGoogleConcurrentChangesTests.swift
//  DDiary
//

import SwiftData
import XCTest
@testable import DDiary

/// Changes made to measurements while a sync is running.
@MainActor
final class SyncWithGoogleConcurrentChangesTests: XCTestCase {
    func test_bpEditedDuringUpload_sendsNewValuesAndMarksSuccess() async throws {
        let measurements = MockMeasurementsRepository()
        let analytics = MockAnalyticsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, analytics: analytics, client: client)
        let bp = makeBP(systolic: 120)
        try await measurements.insertBP(bp)

        client.upsertPauses = 2
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await UpdateBPMeasurementUseCase(measurementsRepository: measurements, analyticsRepository: analytics)
            .execute(measurement: bp, systolic: 180, diastolic: 95, pulse: 75, comment: "edited")
        client.resume()

        // The first upload is over, but it carried the old values.
        await client.waitUntilPaused()
        XCTAssertEqual(bp.googleSyncStatus, .pending)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 180])
        XCTAssertEqual(client.bpRows.last?.comment, "edited")
        XCTAssertEqual(bp.googleSyncStatus, .success)
    }

    func test_glucoseEditedDuringUpload_sendsNewValuesAndMarksSuccess() async throws {
        let measurements = MockMeasurementsRepository()
        let analytics = MockAnalyticsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, analytics: analytics, client: client)
        let glucose = makeGlucose(value: 5.6)
        try await measurements.insertGlucose(glucose)

        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await UpdateGlucoseMeasurementUseCase(measurementsRepository: measurements, analyticsRepository: analytics)
            .execute(
                measurement: glucose,
                value: 9.1,
                unit: .mmolL,
                measurementType: .afterMeal2h,
                mealSlot: .lunch,
                comment: nil
            )
        client.resume()
        await sync.value

        XCTAssertEqual(client.glucoseRows.map(\.value), [5.6, 9.1])
        XCTAssertEqual(client.glucoseRows.last?.mealSlot, .lunch)
        XCTAssertEqual(glucose.googleSyncStatus, .success)
    }

    func test_uploadFailsAndRecordEditedMeanwhile_keepsEditPendingForNextSync() async throws {
        let measurements = MockMeasurementsRepository()
        let analytics = MockAnalyticsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, analytics: analytics, client: client)
        let bp = makeBP(systolic: 120)
        try await measurements.insertBP(bp)

        client.upsertError = TestError.forced
        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await UpdateBPMeasurementUseCase(measurementsRepository: measurements, analyticsRepository: analytics)
            .execute(measurement: bp, systolic: 180, diastolic: 95, pulse: 75, comment: nil)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120])
        XCTAssertEqual(bp.googleSyncStatus, .pending)
        XCTAssertNil(bp.googleLastError)

        client.upsertError = nil
        await sut.syncPendingMeasurements()

        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 180])
        XCTAssertEqual(bp.googleSyncStatus, .success)
    }

    func test_recordsAddedDuringUpload_areSentWithoutAnotherCall() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        try await measurements.insertBP(makeBP(systolic: 120))

        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        let addedBP = makeBP(systolic: 135)
        let addedGlucose = makeGlucose(value: 7.2)
        try await measurements.insertBP(addedBP)
        try await measurements.insertGlucose(addedGlucose)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 135])
        XCTAssertEqual(client.glucoseRows.map(\.value), [7.2])
        XCTAssertEqual(addedBP.googleSyncStatus, .success)
        XCTAssertEqual(addedGlucose.googleSyncStatus, .success)
    }

    func test_repeatedRequestsDuringSync_leadToAtMostOneExtraPass() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        try await measurements.insertBP(makeBP(systolic: 120))

        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await measurements.insertBP(makeBP(systolic: 135))
        for _ in 0..<5 {
            await sut.syncPendingMeasurements()
        }
        client.resume()
        await sync.value

        XCTAssertEqual(client.ensureCount, 2)
        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 135])
    }

    func test_repeatedRequestsDuringFailingPreflight_retryItOnce() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        try await measurements.insertBP(makeBP(systolic: 120))

        client.ensureError = TestError.forced
        client.ensurePauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        for _ in 0..<5 {
            await sut.syncPendingMeasurements()
        }
        client.resume()
        await sync.value

        XCTAssertEqual(client.ensureCount, 2)
        XCTAssertTrue(client.bpRows.isEmpty)
    }

    func test_alwaysFailingClient_sendsEachRecordOnceAndReportsMatchingCounts() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        let bp = makeBP(systolic: 120)
        let glucose = makeGlucose(value: 5.6)
        try await measurements.insertBP(bp)
        try await measurements.insertGlucose(glucose)

        let counts = FinishedCountsStore()
        let observer = observeFinishedCounts(into: counts)
        defer { NotificationCenter.default.removeObserver(observer) }

        client.upsertError = TestError.forced
        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        let added = makeBP(systolic: 135)
        try await measurements.insertBP(added)
        await sut.syncPendingMeasurements()
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 135])
        XCTAssertEqual(client.glucoseRows.count, 1)
        XCTAssertEqual(bp.googleSyncStatus, .failed)
        XCTAssertEqual(added.googleSyncStatus, .failed)
        XCTAssertEqual(glucose.googleSyncStatus, .failed)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.failed, 3)
    }

    func test_recordsDeletedDuringUpload_areNotRecreated() async throws {
        let container = try ModelContainer(
            for: Schema(versionedSchema: DDiarySchemaV1.self),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none)]
        )
        let measurements = SwiftDataMeasurementsRepository(modelContext: ModelContext(container))
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        let uploading = makeBP(systolic: 120, timestamp: Date(timeIntervalSinceNow: -60))
        let queued = makeBP(systolic: 135)
        try await measurements.insertBP(uploading)
        try await measurements.insertBP(queued)
        let uploadingID = uploading.id
        let queuedID = queued.id

        let counts = FinishedCountsStore()
        let observer = observeFinishedCounts(into: counts)
        defer { NotificationCenter.default.removeObserver(observer) }

        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await measurements.deleteBP(uploading)
        try await measurements.deleteBP(queued)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.id), [uploadingID])
        let restoredUploading = try await measurements.bpMeasurement(id: uploadingID)
        let restoredQueued = try await measurements.bpMeasurement(id: queuedID)
        XCTAssertNil(restoredUploading)
        XCTAssertNil(restoredQueued)
        XCTAssertEqual(counts.pending, 0)
        XCTAssertEqual(counts.failed, 0)
    }

    func test_automaticSync_withNothingUnsent_doesNotCallClient() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        let bp = makeBP(systolic: 120)
        bp.googleSyncStatus = .success
        try await measurements.insertBP(bp)

        await sut.syncPendingMeasurementsIfConnected()

        XCTAssertEqual(client.ensureCount, 0)
        XCTAssertTrue(client.bpRows.isEmpty)
    }

    func test_automaticSync_withFailedRecord_sendsIt() async throws {
        let measurements = MockMeasurementsRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(measurements: measurements, client: client)
        let glucose = makeGlucose(value: 5.6)
        glucose.googleSyncStatus = .failed
        try await measurements.insertGlucose(glucose)

        await sut.syncPendingMeasurementsIfConnected()

        XCTAssertEqual(client.glucoseRows.count, 1)
        XCTAssertEqual(glucose.googleSyncStatus, .success)
    }

    func test_disconnectDuringUpload_leavesRecordsPendingAndStopsSending() async throws {
        let measurements = MockMeasurementsRepository()
        let google = MockGoogleIntegrationRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(google: google, measurements: measurements, client: client)
        let first = makeBP(systolic: 120, timestamp: Date(timeIntervalSinceNow: -60))
        let second = makeBP(systolic: 135)
        try await measurements.insertBP(first)
        try await measurements.insertBP(second)

        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        let integration = try await google.getOrCreate()
        try await google.clearTokens(integration)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120])
        XCTAssertEqual(first.googleSyncStatus, .pending)
        XCTAssertNil(first.googleLastSyncAt)
        XCTAssertEqual(second.googleSyncStatus, .pending)
    }

    func test_reconnectToAnotherSpreadsheetDuringUpload_sendsEverythingToTheNewOne() async throws {
        let measurements = MockMeasurementsRepository()
        let google = MockGoogleIntegrationRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(google: google, measurements: measurements, client: client)
        let bp = makeBP(systolic: 120)
        let glucose = makeGlucose(value: 5.6)
        try await measurements.insertBP(bp)
        try await measurements.insertGlucose(glucose)

        client.upsertPauses = 2
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await reconnect(google, to: "sheet-b")
        await sut.syncPendingMeasurements()
        client.resume()

        // The upload to the old spreadsheet is over; the record is being sent to the new one.
        await client.waitUntilPaused()
        XCTAssertEqual(bp.googleSyncStatus, .pending)
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpTargets, ["sheet123", "sheet-b"])
        XCTAssertEqual(client.glucoseTargets, ["sheet-b"])
        XCTAssertEqual(bp.googleSyncStatus, .success)
        XCTAssertEqual(glucose.googleSyncStatus, .success)
    }

    func test_uploadFailsAfterSpreadsheetChanged_doesNotMarkRecordFailed() async throws {
        let measurements = MockMeasurementsRepository()
        let google = MockGoogleIntegrationRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(google: google, measurements: measurements, client: client)
        let bp = makeBP(systolic: 120)
        try await measurements.insertBP(bp)

        client.upsertError = TestError.forced
        client.upsertPauses = 1
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        try await reconnect(google, to: "sheet-b")
        client.resume()
        await sync.value

        XCTAssertEqual(bp.googleSyncStatus, .pending)
        XCTAssertNil(bp.googleLastError)
    }

    func test_recordFailedForOldSpreadsheet_isSentToTheNewOneInTheSameRun() async throws {
        let measurements = MockMeasurementsRepository()
        let google = MockGoogleIntegrationRepository()
        let client = GatedGoogleSheetsClient()
        let sut = try await makeConnectedSUT(google: google, measurements: measurements, client: client)
        let failing = makeBP(systolic: 120, timestamp: Date(timeIntervalSinceNow: -60))
        let uploading = makeBP(systolic: 135)
        try await measurements.insertBP(failing)
        try await measurements.insertBP(uploading)

        client.upsertError = TestError.forced
        client.upsertPauses = 2
        let sync = Task { await sut.syncPendingMeasurements() }
        await client.waitUntilPaused()
        client.resume()
        await client.waitUntilPaused()
        client.upsertError = nil
        try await reconnect(google, to: "sheet-b")
        await sut.syncPendingMeasurements()
        client.resume()
        await sync.value

        XCTAssertEqual(client.bpRows.map(\.systolic), [120, 135, 120, 135])
        XCTAssertEqual(client.bpTargets, ["sheet123", "sheet123", "sheet-b", "sheet-b"])
        XCTAssertEqual(failing.googleSyncStatus, .success)
        XCTAssertEqual(uploading.googleSyncStatus, .success)
    }

    // MARK: - Helpers

    private func reconnect(_ google: MockGoogleIntegrationRepository, to spreadsheetId: String) async throws {
        let integration = try await google.getOrCreate()
        try await google.clearTokens(integration)
        integration.isEnabled = true
        integration.spreadsheetId = spreadsheetId
        try await google.setRefreshToken("token")
    }

    private func makeConnectedSUT(
        google: MockGoogleIntegrationRepository = MockGoogleIntegrationRepository(),
        measurements: any MeasurementsRepository,
        analytics: MockAnalyticsRepository = MockAnalyticsRepository(),
        client: GatedGoogleSheetsClient
    ) async throws -> SyncWithGoogleUseCase {
        let integration = try await google.getOrCreate()
        integration.isEnabled = true
        integration.spreadsheetId = "sheet123"
        try await google.setRefreshToken("token")
        return SyncWithGoogleUseCase(
            googleIntegrationRepository: google,
            measurementsRepository: measurements,
            analyticsRepository: analytics,
            googleSheetsClient: client
        )
    }

    private func makeBP(systolic: Int, timestamp: Date = Date()) -> BPMeasurement {
        BPMeasurement(timestamp: timestamp, systolic: systolic, diastolic: 80, pulse: 70, comment: nil)
    }

    private func makeGlucose(value: Double) -> GlucoseMeasurement {
        GlucoseMeasurement(
            timestamp: Date(),
            value: value,
            unit: .mmolL,
            measurementType: .beforeMeal,
            mealSlot: .breakfast,
            comment: nil
        )
    }

    private func observeFinishedCounts(into store: FinishedCountsStore) -> NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: .googleSyncLifecycleChanged, object: nil, queue: nil) { notification in
            guard
                let phase = notification.userInfo?[GoogleSyncLifecycleUserInfoKey.phase.rawValue] as? String,
                phase == "finished"
            else {
                return
            }
            store.set(
                pending: notification.userInfo?[GoogleSyncLifecycleUserInfoKey.pendingCount.rawValue] as? Int,
                failed: notification.userInfo?[GoogleSyncLifecycleUserInfoKey.failedCount.rawValue] as? Int
            )
        }
    }
}

private final class FinishedCountsStore: @unchecked Sendable {
    private(set) var pending: Int?
    private(set) var failed: Int?

    func set(pending: Int?, failed: Int?) {
        self.pending = pending
        self.failed = failed
    }
}

/// Records what was sent and suspends a call until the test resumes it.
@MainActor
private final class GatedGoogleSheetsClient: GoogleSheetsClient {
    /// Number of upcoming calls of each kind to suspend.
    var ensurePauses = 0
    var upsertPauses = 0
    var ensureError: Error?
    var upsertError: Error?

    private(set) var ensureCount = 0
    private(set) var bpRows: [GoogleSheetsBPRow] = []
    private(set) var glucoseRows: [GoogleSheetsGlucoseRow] = []
    /// Spreadsheet each row of `bpRows` / `glucoseRows` was sent to.
    private(set) var bpTargets: [String] = []
    private(set) var glucoseTargets: [String] = []

    private var suspendedCall: CheckedContinuation<Void, Never>?
    private var pauseWaiter: CheckedContinuation<Void, Never>?

    func waitUntilPaused() async {
        guard suspendedCall == nil else { return }
        await withCheckedContinuation { pauseWaiter = $0 }
    }

    func resume() {
        let call = suspendedCall
        suspendedCall = nil
        call?.resume()
    }

    func ensureSheetsAndHeaders(credentials: GoogleSheetsCredentials) async throws {
        ensureCount += 1
        if ensurePauses > 0 {
            ensurePauses -= 1
            await pause()
        }
        if let ensureError { throw ensureError }
    }

    func upsertBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws {
        bpRows.append(row)
        bpTargets.append(credentials.spreadsheetId)
        try await finishUpsert()
    }

    func upsertGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws {
        glucoseRows.append(row)
        glucoseTargets.append(credentials.spreadsheetId)
        try await finishUpsert()
    }

    func appendBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws {}
    func appendGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws {}

    private func finishUpsert() async throws {
        if upsertPauses > 0 {
            upsertPauses -= 1
            await pause()
        }
        if let upsertError { throw upsertError }
    }

    private func pause() async {
        await withCheckedContinuation { continuation in
            suspendedCall = continuation
            pauseWaiter?.resume()
            pauseWaiter = nil
        }
    }
}
