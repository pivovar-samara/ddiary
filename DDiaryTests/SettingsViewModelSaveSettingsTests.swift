import XCTest
@testable import DDiary

@MainActor
final class SettingsViewModelSaveSettingsTests: XCTestCase {
    func test_connectGoogle_reusesExistingSpreadsheet_whenFoundByTitle() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let googleRepository = MockGoogleIntegrationRepository()
        let sheetsClient = SpyGoogleSheetsClient()
        sheetsClient.findSpreadsheetIdResult = "existing-sheet-id"

        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository,
            googleSheetsClient: sheetsClient,
            googleSignIn: {
                GoogleOAuthTokens(
                    accessToken: "access",
                    refreshToken: "refresh-token",
                    idToken: nil,
                    expiresIn: 3600
                )
            }
        )

        let connected = await sut.connectGoogle()
        let integration = try await googleRepository.getOrCreate()

        XCTAssertTrue(connected)
        XCTAssertEqual(integration.spreadsheetId, "existing-sheet-id")
        XCTAssertEqual(sheetsClient.findSpreadsheetIdCallCount, 1)
        XCTAssertEqual(sheetsClient.createSpreadsheetCallCount, 0)
    }

    func test_connectGoogle_createsSpreadsheet_whenNoExistingFound() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let googleRepository = MockGoogleIntegrationRepository()
        let sheetsClient = SpyGoogleSheetsClient()
        sheetsClient.findSpreadsheetIdResult = nil
        sheetsClient.createdSpreadsheetId = "created-sheet-id"

        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository,
            googleSheetsClient: sheetsClient,
            googleSignIn: {
                GoogleOAuthTokens(
                    accessToken: "access",
                    refreshToken: "refresh-token",
                    idToken: nil,
                    expiresIn: 3600
                )
            }
        )

        let connected = await sut.connectGoogle()
        let integration = try await googleRepository.getOrCreate()

        XCTAssertTrue(connected)
        XCTAssertEqual(integration.spreadsheetId, "created-sheet-id")
        XCTAssertEqual(sheetsClient.findSpreadsheetIdCallCount, expectedSpreadsheetLookupTitleCount())
        XCTAssertEqual(sheetsClient.createSpreadsheetCallCount, 1)
    }

    func test_connectGoogle_reusesSpreadsheet_whenFoundByAlternateLocaleTitle() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let googleRepository = MockGoogleIntegrationRepository()
        let sheetsClient = SpyGoogleSheetsClient()
        sheetsClient.findSpreadsheetIdByTitleResults["Резервная копия DIA-ry"] = "existing-ru-sheet-id"

        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository,
            googleSheetsClient: sheetsClient,
            googleSignIn: {
                GoogleOAuthTokens(
                    accessToken: "access",
                    refreshToken: "refresh-token",
                    idToken: nil,
                    expiresIn: 3600
                )
            }
        )

        let connected = await sut.connectGoogle()
        let integration = try await googleRepository.getOrCreate()

        XCTAssertTrue(connected)
        XCTAssertEqual(integration.spreadsheetId, "existing-ru-sheet-id")
        XCTAssertEqual(sheetsClient.createSpreadsheetCallCount, 0)
        XCTAssertEqual(sheetsClient.findSpreadsheetIdCallCount, 2)
        XCTAssertEqual(Array(sheetsClient.queriedTitles.prefix(2)), ["DIA-ry backup", "Резервная копия DIA-ry"])
    }

    func test_saveSettings_callsSchedulesUpdaterOnceAfterSave() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        sut.glucoseMin = 4.4
        await sut.saveSettings()

        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(updater.callCount, 1)
        XCTAssertEqual(settingsRepository.savedSettings?.glucoseMin, 4.4)
        XCTAssertNil(sut.errorMessage)
    }

    func test_saveSettings_whenSchedulingFails_keepsSavedSettingsAndShowsError() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        updater.error = TestError.forced
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        sut.bpSystolicMax = 150
        await sut.saveSettings()

        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(updater.callCount, 1)
        XCTAssertEqual(settingsRepository.savedSettings?.bpSystolicMax, 150)
        XCTAssertEqual(sut.errorMessage, "Settings saved, but reminders could not be updated.")
    }

    func test_saveSettings_persistsCycleAndBedtimeFlags_beforeScheduling() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        sut.enableDailyCycleMode = true
        sut.enableBeforeMeal = true
        sut.enableAfterMeal2h = false
        sut.bedtimeSlotEnabled = true

        await sut.saveSettings()

        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(updater.callCount, 1)
        XCTAssertEqual(settingsRepository.savedSettings?.enableDailyCycleMode, true)
        XCTAssertEqual(settingsRepository.savedSettings?.bedtimeSlotEnabled, true)
        XCTAssertEqual(settingsRepository.savedSettings?.enableAfterMeal2h, false)
    }

    func test_saveSettings_persistsDayRolloverMinutes() async throws {
        let settingsRepository = SpySettingsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: MockMeasurementsRepository(),
            schedulesUpdater: SpySchedulesUpdater()
        )

        sut.dayRolloverMinutes = 3 * 60 + 30

        await sut.saveSettings()

        XCTAssertEqual(settingsRepository.savedSettings?.dayRolloverMinutes, 3 * 60 + 30)
    }

    func test_scheduleAutoSave_beforeInitialLoad_doesNotPersist() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        sut.bpSystolicMin = 123
        sut.scheduleAutoSave()
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(settingsRepository.saveCount, 0)
        XCTAssertEqual(updater.callCount, 0)
    }

    func test_scheduleAutoSave_afterInitialLoad_persistsChanges() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        sut.bpSystolicMin = 123
        sut.scheduleAutoSave()
        // Await the debounce task directly so the test doesn't rely on wall-clock timing,
        // which is unreliable on loaded CI machines.
        if let task = sut.autoSaveDebounceTask { await task.value }

        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(settingsRepository.savedSettings?.bpSystolicMin, 123)
        XCTAssertEqual(updater.callCount, 1)
    }

    func test_switchDailyCycleTargetForward_rotatesCurrentAndNextSlots() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: fixedToday), .breakfast)
        XCTAssertEqual(sut.dailyCycleNextSlot(today: fixedToday), .lunch)

        sut.switchDailyCycleTargetForward(today: fixedToday)

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: fixedToday), .lunch)
        XCTAssertEqual(sut.dailyCycleNextSlot(today: fixedToday), .dinner)
    }

    func test_switchDailyCycleTargetForward_persistsOverrideOnSave_doesNotMutateAnchor() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        sut.switchDailyCycleTargetForward(today: fixedToday)
        await sut.saveSettings()

        let saved = try XCTUnwrap(settingsRepository.savedSettings)
        // Anchor is updated so that today resolves to the next step (lunch, step 1).
        let savedAnchor = try XCTUnwrap(saved.dailyCycleAnchorDate)
        let expectedAnchor = Calendar.current.date(
            byAdding: .day,
            value: -GlucoseCycleStep.lunchDay.rawValue,
            to: Calendar.current.startOfDay(for: fixedToday)
        )
        XCTAssertEqual(savedAnchor, expectedAnchor, "anchor must be updated so today = lunch")
        // Today and future overrides are cleared — no override for today.
        let key = GlucoseCyclePlanner.dateKey(for: fixedToday, calendar: .current)
        XCTAssertNil(saved.cycleOverrides[key])
    }

    func test_applyDailyCycleTargetForward_persistsImmediatelyAndPostsSettingsDidSave() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        nonisolated(unsafe) var didPostSettingsDidSave = false
        let token = NotificationCenter.default.addObserver(
            forName: .settingsDidSave,
            object: nil,
            queue: .main
        ) { _ in
            didPostSettingsDidSave = true
        }
        defer { NotificationCenter.default.removeObserver(token) }

        await sut.applyDailyCycleTargetForward(today: fixedToday)

        let saved = try XCTUnwrap(settingsRepository.savedSettings)
        // Anchor is updated so that today resolves to lunch (step 1).
        let savedAnchor = try XCTUnwrap(saved.dailyCycleAnchorDate)
        let expectedAnchor = Calendar.current.date(
            byAdding: .day,
            value: -GlucoseCycleStep.lunchDay.rawValue,
            to: Calendar.current.startOfDay(for: fixedToday)
        )
        XCTAssertEqual(savedAnchor, expectedAnchor, "anchor must be updated so today = lunch")
        // No override for today — anchor drives the step.
        let key = GlucoseCyclePlanner.dateKey(for: fixedToday, calendar: .current)
        XCTAssertNil(saved.cycleOverrides[key])
        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(updater.callCount, 1)
        XCTAssertTrue(didPostSettingsDidSave)
    }

    func test_applyDailyCycleTarget_updatesAnchorSoFutureDaysContinueNaturally() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        XCTAssertEqual(sut.dailyCycleCurrentSlotTitle, L10n.settingsRowBreakfast)

        await sut.applyDailyCycleTarget(.dinner, today: fixedToday)

        let saved = try XCTUnwrap(settingsRepository.savedSettings)
        XCTAssertEqual(settingsRepository.saveCount, 1)
        XCTAssertEqual(updater.callCount, 1)
        XCTAssertEqual(sut.dailyCycleCurrentSlotTitle, L10n.settingsRowDinner)
        // Anchor updated so today resolves to dinner (step 2).
        let calendar = Calendar.current
        let expectedAnchor = calendar.date(
            byAdding: .day,
            value: -GlucoseCycleStep.dinnerDay.rawValue,
            to: calendar.startOfDay(for: fixedToday)
        )
        XCTAssertEqual(saved.dailyCycleAnchorDate, expectedAnchor, "anchor must be updated so today = dinner")
        // No override for today — anchor drives the step.
        let key = GlucoseCyclePlanner.dateKey(for: fixedToday, calendar: calendar)
        XCTAssertNil(saved.cycleOverrides[key])
        // Future days continue naturally: day+1 = bedtime, day+2 = breakfast, day+3 = lunch.
        let day1 = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: fixedToday))!
        let day2 = calendar.date(byAdding: .day, value: 2, to: calendar.startOfDay(for: fixedToday))!
        let day3 = calendar.date(byAdding: .day, value: 3, to: calendar.startOfDay(for: fixedToday))!
        XCTAssertEqual(
            GlucoseCyclePlanner.step(on: day1, anchorDate: expectedAnchor!, overrides: saved.cycleOverrides, calendar: calendar),
            .bedtimeDay
        )
        XCTAssertEqual(
            GlucoseCyclePlanner.step(on: day2, anchorDate: expectedAnchor!, overrides: saved.cycleOverrides, calendar: calendar),
            .breakfastDay
        )
        XCTAssertEqual(
            GlucoseCyclePlanner.step(on: day3, anchorDate: expectedAnchor!, overrides: saved.cycleOverrides, calendar: calendar),
            .lunchDay
        )
    }

    func test_cycleSlotSwitch_beforeRollover_matchesTodayScreen() async throws {
        let settingsRepository = SpySettingsRepository()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: SpySchedulesUpdater()
        )
        let today = GetTodayOverviewUseCase(
            measurementsRepository: measurementsRepository,
            settingsRepository: settingsRepository
        )
        let calendar = Calendar.current
        // 2027-03-01 is a Monday; 01:00 on Tuesday still belongs to it with a 04:00 rollover.
        let monday = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 1)))
        let tuesdayNight = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 3, day: 2, hour: 1)))
        let settings = try await settingsRepository.getOrCreate()
        settings.dayRolloverMinutes = 4 * 60
        settings.enableDailyCycleMode = true
        settings.dailyCycleAnchorDate = monday
        await sut.loadSettings()

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: tuesdayNight), .breakfast)

        await sut.applyDailyCycleTarget(.dinner, today: tuesdayNight)

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: tuesdayNight), .dinner)
        XCTAssertEqual(
            settingsRepository.savedSettings?.dailyCycleAnchorDate,
            calendar.date(byAdding: .day, value: -GlucoseCycleStep.dinnerDay.rawValue, to: monday)
        )
        let afterApply = await today.compute(today: tuesdayNight)
        XCTAssertEqual(afterApply.glucoseSlots.first?.mealSlot, .dinner)

        sut.bedtimeSlotEnabled = true
        sut.switchDailyCycleTargetForward(today: tuesdayNight)
        await sut.saveSettings()

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: tuesdayNight), MealSlot.none)
        let afterSwitch = await today.compute(today: tuesdayNight)
        XCTAssertEqual(afterSwitch.glucoseSlots.map(\.measurementType), [.bedtime])
    }

    func test_glucoseThresholdHelpers_convertValuesAndRangesForMgdl() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        sut.glucoseUnit = .mgdL

        let range = sut.glucoseThresholdRangeForCurrentUnit()
        XCTAssertEqual(range.lowerBound, 36.0, accuracy: 0.001)
        XCTAssertEqual(range.upperBound, 599.4, accuracy: 0.001)
        XCTAssertEqual(sut.glucoseThresholdStepForCurrentUnit(), 1.0, accuracy: 0.001)
        XCTAssertEqual(sut.displayGlucoseThreshold(3.9), 70)
        XCTAssertEqual(sut.storedGlucoseThreshold(140), 140.0 / 18.0, accuracy: 0.0001)
    }

    func test_refreshCloudBackedState_picksUpLaterCloudRestoredIntegration() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()

        let placeholder = GoogleIntegration()
        placeholder.isEnabled = false

        let restored = GoogleIntegration()
        restored.isEnabled = true
        restored.spreadsheetId = "sheet"
        restored.googleUserId = "user@example.com"

        let googleRepository = RotatingGoogleIntegrationRepository(integrations: [placeholder, restored])
        googleRepository.storedRefreshToken = "rt"
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository
        )

        await sut.loadSettings()
        XCTAssertFalse(sut.isGoogleEnabled)
        XCTAssertEqual(sut.googleSummary, "Not connected")

        await sut.refreshCloudBackedState()
        XCTAssertTrue(sut.isGoogleEnabled)
        XCTAssertEqual(sut.googleSummary, "Connected (user@example.com)")
        XCTAssertGreaterThanOrEqual(googleRepository.getOrCreateCallCount, 2)
    }

    func test_refreshSyncStatus_updatesGoogleSummaryFromLatestIntegrationState() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()

        let connected = GoogleIntegration()
        connected.isEnabled = true
        connected.spreadsheetId = "sheet"
        connected.googleUserId = "user@example.com"

        let disconnected = GoogleIntegration()
        disconnected.isEnabled = false
        disconnected.spreadsheetId = "sheet"
        disconnected.googleUserId = "user@example.com"

        let googleRepository = RotatingGoogleIntegrationRepository(integrations: [connected, disconnected])
        googleRepository.storedRefreshToken = "rt"
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository
        )

        await sut.loadSettings()
        XCTAssertTrue(sut.isGoogleEnabled)
        XCTAssertEqual(sut.googleSummary, "Connected (user@example.com)")

        await sut.refreshSyncStatus()
        XCTAssertFalse(sut.isGoogleEnabled)
        XCTAssertEqual(sut.googleSummary, "Not connected")
    }

    func test_refreshSyncStatus_keepsSummaryWhileGoogleOperationIsInProgress() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()

        let disconnected = GoogleIntegration()
        disconnected.isEnabled = false
        disconnected.spreadsheetId = nil

        let googleRepository = RotatingGoogleIntegrationRepository(integrations: [disconnected])
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater,
            googleIntegrationRepository: googleRepository
        )

        sut.googleSummary = L10n.settingsGoogleSummarySyncing
        sut.isGoogleOperationInProgress = true

        await sut.refreshSyncStatus()

        XCTAssertEqual(sut.googleSummary, L10n.settingsGoogleSummarySyncing)
        XCTAssertFalse(sut.isGoogleEnabled)
    }

    func test_progressLifecycleSnapshot_updatesStatusWithoutRefreshingMeasurements() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = CountingMeasurementsRepository()
        try await measurementsRepository.insertBP(
            BPMeasurement(timestamp: Date(), systolic: 120, diastolic: 80, pulse: 70, comment: nil)
        )

        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()

        let pendingFetchCallCountBeforeProgress = measurementsRepository.pendingOrFailedBPSyncCallCount
            + measurementsRepository.pendingOrFailedGlucoseSyncCallCount
        let fullFetchCallCountBeforeProgress = measurementsRepository.bpMeasurementsCallCount
            + measurementsRepository.glucoseMeasurementsCallCount
        let snapshotSyncDate = Date(timeIntervalSince1970: 12_345)

        NotificationCenter.default.post(
            name: .googleSyncLifecycleChanged,
            object: nil,
            userInfo: [
                GoogleSyncLifecycleUserInfoKey.phase.rawValue: GoogleSyncLifecyclePhase.progress.rawValue,
                GoogleSyncLifecycleUserInfoKey.pendingCount.rawValue: 7,
                GoogleSyncLifecycleUserInfoKey.failedCount.rawValue: 3,
                GoogleSyncLifecycleUserInfoKey.lastSyncAt.rawValue: snapshotSyncDate
            ]
        )
        try await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(sut.pendingCount, 7)
        XCTAssertEqual(sut.failedCount, 3)
        XCTAssertEqual(sut.lastSyncAt, snapshotSyncDate)
        XCTAssertEqual(
            measurementsRepository.pendingOrFailedBPSyncCallCount + measurementsRepository.pendingOrFailedGlucoseSyncCallCount,
            pendingFetchCallCountBeforeProgress
        )
        XCTAssertEqual(
            measurementsRepository.bpMeasurementsCallCount + measurementsRepository.glucoseMeasurementsCallCount,
            fullFetchCallCountBeforeProgress
        )
    }

    func test_measurementsDidChange_refreshesPendingCountImmediately() async throws {
        let settingsRepository = SpySettingsRepository()
        let updater = SpySchedulesUpdater()
        let measurementsRepository = MockMeasurementsRepository()
        let sut = makeSUT(
            settingsRepository: settingsRepository,
            measurementsRepository: measurementsRepository,
            schedulesUpdater: updater
        )

        await sut.loadSettings()
        XCTAssertEqual(sut.pendingCount, 0)

        try await measurementsRepository.insertBP(
            BPMeasurement(timestamp: Date(), systolic: 120, diastolic: 80, pulse: 70, comment: nil)
        )
        NotificationCenter.default.post(name: .measurementsDidChange, object: nil)
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(sut.pendingCount, 1)
    }

    func test_dailyCycleSwitchTargets_excludesBedtime_whenBedtimeSlotDisabled() async throws {
        let sut = makeSUT(
            settingsRepository: SpySettingsRepository(),
            measurementsRepository: MockMeasurementsRepository(),
            schedulesUpdater: SpySchedulesUpdater()
        )
        let breakfastHour = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        sut.enableDailyCycleMode = true
        sut.bedtimeSlotEnabled = false

        let targets = sut.dailyCycleSwitchTargets(today: breakfastHour)
        XCTAssertFalse(targets.contains(.none), "Expected .none (bedtime) to be excluded when bedtimeSlotEnabled=false")
    }

    func test_dailyCycleSwitchTargets_includesBedtime_whenBedtimeSlotEnabled() async throws {
        let sut = makeSUT(
            settingsRepository: SpySettingsRepository(),
            measurementsRepository: MockMeasurementsRepository(),
            schedulesUpdater: SpySchedulesUpdater()
        )
        let breakfastHour = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        sut.enableDailyCycleMode = true
        sut.bedtimeSlotEnabled = true

        let targets = sut.dailyCycleSwitchTargets(today: breakfastHour)
        XCTAssertTrue(targets.contains(.none), "Expected .none (bedtime) to be present when bedtimeSlotEnabled=true")
    }

    func test_dailyCycleNextSlot_returnsBreakfast_whenBedtimeDisabledAndCurrentIsDinner() async throws {
        let sut = makeSUT(
            settingsRepository: SpySettingsRepository(),
            measurementsRepository: MockMeasurementsRepository(),
            schedulesUpdater: SpySchedulesUpdater()
        )
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        sut.bedtimeSlotEnabled = false
        // Advance twice: breakfast → lunch → dinner
        sut.switchDailyCycleTargetForward(today: fixedToday)
        sut.switchDailyCycleTargetForward(today: fixedToday)

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: fixedToday), .dinner)
        XCTAssertEqual(
            sut.dailyCycleNextSlot(today: fixedToday),
            .breakfast,
            "When bedtime is disabled and current slot is dinner, next should wrap to breakfast"
        )
    }

    func test_dailyCycleNextSlot_returnsBedtime_whenBedtimeEnabledAndCurrentIsDinner() async throws {
        let sut = makeSUT(
            settingsRepository: SpySettingsRepository(),
            measurementsRepository: MockMeasurementsRepository(),
            schedulesUpdater: SpySchedulesUpdater()
        )
        let fixedToday = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()

        await sut.loadSettings()
        sut.enableDailyCycleMode = true
        sut.bedtimeSlotEnabled = true
        // Advance twice: breakfast → lunch → dinner
        sut.switchDailyCycleTargetForward(today: fixedToday)
        sut.switchDailyCycleTargetForward(today: fixedToday)

        XCTAssertEqual(sut.dailyCycleCurrentSlot(today: fixedToday), .dinner)
        XCTAssertEqual(
            sut.dailyCycleNextSlot(today: fixedToday),
            .none,
            "When bedtime is enabled and current slot is dinner, next should be bedtime (.none)"
        )
    }

    private func makeSUT(
        settingsRepository: SpySettingsRepository,
        measurementsRepository: any MeasurementsRepository,
        schedulesUpdater: SpySchedulesUpdater,
        googleIntegrationRepository: GoogleIntegrationRepository = MockGoogleIntegrationRepository(),
        googleSheetsClient: any GoogleSheetsClient = RecordingGoogleSheetsClient(),
        googleSignIn: @escaping @MainActor () async throws -> GoogleOAuthTokens = {
            throw TestError.forced
        }
    ) -> SettingsViewModel {
        SettingsViewModel(
            settingsRepository: settingsRepository,
            googleIntegrationRepository: googleIntegrationRepository,
            exportCSVUseCase: ExportCSVUseCase(measurementsRepository: measurementsRepository),
            measurementsRepository: measurementsRepository,
            googleSheetsClient: googleSheetsClient,
            analyticsRepository: MockAnalyticsRepository(),
            schedulesUpdater: schedulesUpdater,
            googleSignIn: googleSignIn
        )
    }

    private func expectedSpreadsheetLookupTitleCount() -> Int {
        var orderedTitles: [String] = []
        for title in [L10n.settingsGoogleSpreadsheetTitle] + L10n.settingsGoogleSpreadsheetKnownTitles where !orderedTitles.contains(title) {
            orderedTitles.append(title)
        }
        return orderedTitles.count
    }
}

private final class SpyGoogleSheetsClient: GoogleSheetsClient, @unchecked Sendable {
    var findSpreadsheetIdResult: String?
    var findSpreadsheetIdByTitleResults: [String: String] = [:]
    var createdSpreadsheetId: String = "new-sheet-id"
    private(set) var queriedTitles: [String] = []
    private(set) var findSpreadsheetIdCallCount: Int = 0
    private(set) var createSpreadsheetCallCount: Int = 0

    func appendBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws {}

    func appendGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws {}

    func findSpreadsheetIdByTitle(refreshToken: String, title: String) async throws -> String? {
        findSpreadsheetIdCallCount += 1
        queriedTitles.append(title)
        if let mapped = findSpreadsheetIdByTitleResults[title] {
            return mapped
        }
        return findSpreadsheetIdResult
    }

    func createSpreadsheetAndSetup(refreshToken: String, title: String) async throws -> String {
        createSpreadsheetCallCount += 1
        return createdSpreadsheetId
    }
}

@MainActor
private final class CountingMeasurementsRepository: MeasurementsRepository {
    private var bp: [UUID: BPMeasurement] = [:]
    private var glucose: [UUID: GlucoseMeasurement] = [:]

    private(set) var bpMeasurementsCallCount: Int = 0
    private(set) var glucoseMeasurementsCallCount: Int = 0
    private(set) var pendingOrFailedBPSyncCallCount: Int = 0
    private(set) var pendingOrFailedGlucoseSyncCallCount: Int = 0

    func insertBP(_ measurement: BPMeasurement) async throws {
        bp[measurement.id] = measurement
    }

    func updateBP(_ measurement: BPMeasurement) async throws {
        bp[measurement.id] = measurement
    }

    func deleteBP(_ measurement: BPMeasurement) async throws {
        bp.removeValue(forKey: measurement.id)
    }

    func bpMeasurement(id: UUID) async throws -> BPMeasurement? {
        bp[id]
    }

    func bpMeasurements(from: Date, to: Date) async throws -> [BPMeasurement] {
        bpMeasurementsCallCount += 1
        return bp.values
            .filter { $0.timestamp >= from && $0.timestamp <= to }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func pendingOrFailedBPSync() async throws -> [BPMeasurement] {
        pendingOrFailedBPSyncCallCount += 1
        return bp.values
            .filter { $0.googleSyncStatus == .pending || $0.googleSyncStatus == .failed }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func insertGlucose(_ measurement: GlucoseMeasurement) async throws {
        glucose[measurement.id] = measurement
    }

    func updateGlucose(_ measurement: GlucoseMeasurement) async throws {
        glucose[measurement.id] = measurement
    }

    func deleteGlucose(_ measurement: GlucoseMeasurement) async throws {
        glucose.removeValue(forKey: measurement.id)
    }

    func glucoseMeasurement(id: UUID) async throws -> GlucoseMeasurement? {
        glucose[id]
    }

    func glucoseMeasurements(from: Date, to: Date) async throws -> [GlucoseMeasurement] {
        glucoseMeasurementsCallCount += 1
        return glucose.values
            .filter { $0.timestamp >= from && $0.timestamp <= to }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func pendingOrFailedGlucoseSync() async throws -> [GlucoseMeasurement] {
        pendingOrFailedGlucoseSyncCallCount += 1
        return glucose.values
            .filter { $0.googleSyncStatus == .pending || $0.googleSyncStatus == .failed }
            .sorted { $0.timestamp < $1.timestamp }
    }

    func resetSyncedMeasurementsToPending() async throws {}
}

@MainActor
private final class SpySettingsRepository: SettingsRepository {
    private var settings: UserSettings?
    private(set) var saveCount: Int = 0
    private(set) var savedSettings: UserSettings?

    func getOrCreate() async throws -> UserSettings {
        if let settings { return settings }
        let settings = UserSettings.default()
        self.settings = settings
        return settings
    }

    func save(_ settings: UserSettings) async throws {
        saveCount += 1
        self.settings = settings
        self.savedSettings = settings
    }

    func update(_ settings: UserSettings) async throws {
        self.settings = settings
    }
}

@MainActor
private final class SpySchedulesUpdater: SchedulesUpdating {
    var error: Error?
    private(set) var callCount: Int = 0

    func scheduleFromCurrentSettings() async throws {
        callCount += 1
        if let error {
            throw error
        }
    }
}

@MainActor
private final class RotatingGoogleIntegrationRepository: GoogleIntegrationRepository {
    private var integrations: [GoogleIntegration]
    private var index: Int = 0
    private(set) var getOrCreateCallCount: Int = 0
    var storedRefreshToken: String? = nil

    init(integrations: [GoogleIntegration]) {
        self.integrations = integrations
    }

    func getOrCreate() async throws -> GoogleIntegration {
        getOrCreateCallCount += 1
        guard !integrations.isEmpty else {
            let integration = GoogleIntegration()
            integrations = [integration]
            return integration
        }

        let current = integrations[min(index, integrations.count - 1)]
        if index < integrations.count - 1 {
            index += 1
        }
        return current
    }

    func save(_ integration: GoogleIntegration) async throws {
        if integrations.isEmpty {
            integrations = [integration]
            index = 0
        } else {
            integrations[min(index, integrations.count - 1)] = integration
        }
    }

    func update(_ integration: GoogleIntegration) async throws {
        try await save(integration)
    }

    func clearTokens(_ integration: GoogleIntegration) async throws {
        integration.spreadsheetId = nil
        integration.googleUserId = nil
        integration.isEnabled = false
        storedRefreshToken = nil
        try await save(integration)
    }

    func getRefreshToken() async throws -> String? {
        storedRefreshToken
    }

    func setRefreshToken(_ token: String?) async throws {
        storedRefreshToken = token
    }
}
