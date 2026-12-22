//
//  SettingsViewModelConnectGoogleResyncTests.swift
//  DDiary
//

import XCTest
@testable import DDiary

/// Which measurements have to be sent again after Google is connected.
@MainActor
final class SettingsViewModelConnectGoogleResyncTests: XCTestCase {
    func test_connectGoogle_withNewSpreadsheet_marksSentHistoryPending() async throws {
        let fixture = try await makeFixture()
        fixture.client.createdSpreadsheetId = "created-sheet"

        let connected = await fixture.sut.connectGoogle()

        XCTAssertTrue(connected)
        assertHistoryMarkedForResend(fixture)
    }

    func test_connectGoogle_withSpreadsheetFoundByTitle_marksSentHistoryPending() async throws {
        let fixture = try await makeFixture()
        fixture.client.existingSpreadsheetId = "found-sheet"

        let connected = await fixture.sut.connectGoogle()

        XCTAssertTrue(connected)
        assertHistoryMarkedForResend(fixture)
    }

    func test_connectGoogle_withUnchangedSpreadsheet_keepsStatuses() async throws {
        let fixture = try await makeFixture()
        let integration = try await fixture.google.getOrCreate()
        integration.spreadsheetId = "sheet"

        let connected = await fixture.sut.connectGoogle()

        XCTAssertTrue(connected)
        XCTAssertEqual(integration.spreadsheetId, "sheet")
        XCTAssertEqual(fixture.sentBP.googleSyncStatus, .success)
        XCTAssertEqual(fixture.sentGlucose.googleSyncStatus, .success)
        XCTAssertEqual(fixture.sut.pendingCount, 0)
    }

    func test_connectGoogle_whenSpreadsheetCreationFails_keepsStatuses() async throws {
        let fixture = try await makeFixture()
        fixture.client.createdSpreadsheetId = nil

        _ = await fixture.sut.connectGoogle()

        let integration = try await fixture.google.getOrCreate()
        XCTAssertNil(integration.spreadsheetId)
        XCTAssertEqual(fixture.sentBP.googleSyncStatus, .success)
        XCTAssertEqual(fixture.sentGlucose.googleSyncStatus, .success)
    }

    func test_connectGoogle_whenStatusResetFails_showsErrorAndStaysDisconnected() async throws {
        let google = MockGoogleIntegrationRepository()
        let client = ResyncGoogleSheetsClient()
        client.createdSpreadsheetId = "created-sheet"
        let sut = makeSUT(measurements: FailingResetMeasurementsRepository(), google: google, client: client)

        let connected = await sut.connectGoogle()

        XCTAssertFalse(connected)
        XCTAssertNotNil(sut.errorMessage)
        let integration = try await google.getOrCreate()
        XCTAssertNil(integration.spreadsheetId)
        XCTAssertFalse(integration.isEnabled)
        let token = try await google.getRefreshToken()
        XCTAssertNil(token)
    }

    // MARK: - Helpers

    private struct Fixture {
        let sut: SettingsViewModel
        let google: MockGoogleIntegrationRepository
        let client: ResyncGoogleSheetsClient
        let sentBP: BPMeasurement
        let sentGlucose: GlucoseMeasurement
        let failedBP: BPMeasurement
    }

    /// A disconnected integration and a history that was sent earlier, except for one failed record.
    private func makeFixture() async throws -> Fixture {
        let measurements = MockMeasurementsRepository()
        let google = MockGoogleIntegrationRepository()
        let client = ResyncGoogleSheetsClient()
        let sentBP = BPMeasurement(systolic: 120, diastolic: 80, pulse: 70, googleSyncStatus: .success)
        let sentGlucose = GlucoseMeasurement(
            value: 5.6,
            unit: .mmolL,
            measurementType: .beforeMeal,
            mealSlot: .breakfast,
            googleSyncStatus: .success
        )
        let failedBP = BPMeasurement(systolic: 130, diastolic: 85, pulse: 72, googleSyncStatus: .failed)
        try await measurements.insertBP(sentBP)
        try await measurements.insertBP(failedBP)
        try await measurements.insertGlucose(sentGlucose)

        return Fixture(
            sut: makeSUT(measurements: measurements, google: google, client: client),
            google: google,
            client: client,
            sentBP: sentBP,
            sentGlucose: sentGlucose,
            failedBP: failedBP
        )
    }

    private func assertHistoryMarkedForResend(
        _ fixture: Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(fixture.sentBP.googleSyncStatus, .pending, file: file, line: line)
        XCTAssertEqual(fixture.sentGlucose.googleSyncStatus, .pending, file: file, line: line)
        XCTAssertEqual(fixture.failedBP.googleSyncStatus, .failed, file: file, line: line)
        XCTAssertEqual(fixture.sut.pendingCount, 2, file: file, line: line)
        XCTAssertEqual(fixture.sut.failedCount, 1, file: file, line: line)
    }

    private func makeSUT(
        measurements: any MeasurementsRepository,
        google: MockGoogleIntegrationRepository,
        client: ResyncGoogleSheetsClient
    ) -> SettingsViewModel {
        SettingsViewModel(
            settingsRepository: MockSettingsRepository(),
            googleIntegrationRepository: google,
            exportCSVUseCase: ExportCSVUseCase(measurementsRepository: measurements),
            measurementsRepository: measurements,
            googleSheetsClient: client,
            analyticsRepository: MockAnalyticsRepository(),
            schedulesUpdater: ResyncSchedulesUpdater(),
            googleSignIn: {
                GoogleOAuthTokens(accessToken: "access", refreshToken: "token", idToken: nil, expiresIn: 3600)
            }
        )
    }
}

@MainActor
private final class ResyncSchedulesUpdater: SchedulesUpdating {
    func scheduleFromCurrentSettings() async throws {}
}

@MainActor
private final class ResyncGoogleSheetsClient: GoogleSheetsClient {
    var existingSpreadsheetId: String?
    /// `nil` makes spreadsheet creation fail.
    var createdSpreadsheetId: String?

    func appendBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws {}
    func appendGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws {}

    func findSpreadsheetIdByTitle(refreshToken: String, title: String) async throws -> String? {
        existingSpreadsheetId
    }

    func createSpreadsheetAndSetup(refreshToken: String, title: String) async throws -> String {
        guard let createdSpreadsheetId else { throw TestError.forced }
        return createdSpreadsheetId
    }
}

/// Stands for a store that cannot save the status reset.
@MainActor
private final class FailingResetMeasurementsRepository: MeasurementsRepository {
    func insertBP(_ measurement: BPMeasurement) async throws {}
    func updateBP(_ measurement: BPMeasurement) async throws {}
    func deleteBP(_ measurement: BPMeasurement) async throws {}
    func bpMeasurement(id: UUID) async throws -> BPMeasurement? { nil }
    func bpMeasurements(from: Date, to: Date) async throws -> [BPMeasurement] { [] }
    func pendingOrFailedBPSync() async throws -> [BPMeasurement] { [] }
    func insertGlucose(_ measurement: GlucoseMeasurement) async throws {}
    func updateGlucose(_ measurement: GlucoseMeasurement) async throws {}
    func deleteGlucose(_ measurement: GlucoseMeasurement) async throws {}
    func glucoseMeasurement(id: UUID) async throws -> GlucoseMeasurement? { nil }
    func glucoseMeasurements(from: Date, to: Date) async throws -> [GlucoseMeasurement] { [] }
    func pendingOrFailedGlucoseSync() async throws -> [GlucoseMeasurement] { [] }
    func resetSyncedMeasurementsToPending() async throws { throw TestError.forced }
}
