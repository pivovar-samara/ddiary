import XCTest
@testable import DDiary

// @MainActor: SpyNotificationsRepository and FixedSettingsRepository are main-actor-confined.
// Tests must run serially on the main actor to avoid data races on their mutable spy state.
@MainActor
final class UpdateSchedulesUseCaseTests: XCTestCase {
    func test_requestAuthorizationAndSchedule_whenGranted_reschedulesFromCurrentSettings() async {
        let settings = UserSettings.default()
        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        notificationsRepository.requestAuthorizationResult = true
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository
        )

        await sut.requestAuthorizationAndSchedule()

        XCTAssertEqual(notificationsRepository.requestAuthorizationCallCount, 1)
        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 1)
    }

    func test_requestAuthorizationAndSchedule_withSnoozedPending_usesPreservingCancel() async {
        // scheduleAllNotifications must call cancelAllExceptOneOffRequests (not cancelAll),
        // so that any pending snooze/shifted notifications survive the startup reschedule.
        let settings = UserSettings.default()
        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        notificationsRepository.requestAuthorizationResult = true
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository
        )

        await sut.requestAuthorizationAndSchedule()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 1,
            "scheduleAllNotifications must use the snooze-preserving cancel path")
        XCTAssertEqual(notificationsRepository.cancelAllCount, 0,
            "cancelAll must not be called directly — it would destroy snoozed notifications")
    }

    func test_scheduleFromCurrentSettings_reschedulesBloodPressure_withCorrectTimesAndWeekdays() async throws {
        let settings = UserSettings.default()
        settings.bpTimes = [540, 1260]
        settings.bpActiveWeekdays = [2, 4]

        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: MockAnalyticsRepository()
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 1)
        XCTAssertEqual(notificationsRepository.bpTimes, [540, 1260])
        XCTAssertEqual(notificationsRepository.bpActiveWeekdays, [2, 4])
    }

    func test_scheduleFromCurrentSettings_reschedulesGlucose_withCorrectMealTimesAndFlags() async throws {
        let settings = UserSettings.default()
        settings.breakfastHour = 8
        settings.breakfastMinute = 15
        settings.lunchHour = 13
        settings.lunchMinute = 10
        settings.dinnerHour = 19
        settings.dinnerMinute = 45
        settings.enableBeforeMeal = true
        settings.enableAfterMeal2h = false
        settings.bedtimeSlotEnabled = true
        settings.bedtimeHour = 22
        settings.bedtimeMinute = 30

        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: MockAnalyticsRepository()
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(notificationsRepository.glucoseBreakfast.hour, 8)
        XCTAssertEqual(notificationsRepository.glucoseBreakfast.minute, 15)
        XCTAssertEqual(notificationsRepository.glucoseLunch.hour, 13)
        XCTAssertEqual(notificationsRepository.glucoseDinner.hour, 19)
        XCTAssertEqual(notificationsRepository.enableBeforeMeal, true)
        XCTAssertEqual(notificationsRepository.enableAfterMeal2h, false)
        XCTAssertEqual(notificationsRepository.bedtimeTime?.hour, 22)
        XCTAssertEqual(notificationsRepository.bedtimeTime?.minute, 30)
    }

    func test_scheduleFromCurrentSettings_logsAnalyticsForBothKinds() async throws {
        let settingsRepository = FixedSettingsRepository(settings: UserSettings.default())
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: SpyNotificationsRepository(),
            analyticsRepository: analyticsRepository
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(analyticsRepository.scheduleUpdated, [.bloodPressure, .glucose])
    }

    func test_scheduleFromCurrentSettings_disablesBedtimeWhenBedtimeSlotOff() async throws {
        let settings = UserSettings.default()
        settings.bedtimeSlotEnabled = false
        settings.bedtimeHour = 23
        settings.bedtimeMinute = 5

        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertNil(notificationsRepository.bedtimeTime)
    }

    func test_scheduleFromCurrentSettings_cycleMode_usesCycleScheduling() async throws {
        let settings = UserSettings.default()
        settings.enableDailyCycleMode = true
        settings.currentCycleIndex = 2
        settings.breakfastHour = 8
        settings.breakfastMinute = 0
        settings.lunchHour = 13
        settings.lunchMinute = 0
        settings.dinnerHour = 19
        settings.dinnerMinute = 0
        settings.bedtimeHour = 22
        settings.bedtimeMinute = 15

        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        // Pre-set to true so the assertions below are meaningful (not vacuous).
        notificationsRepository.enableBeforeMeal = true
        notificationsRepository.enableAfterMeal2h = true
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(notificationsRepository.rescheduleGlucoseCycleCallCount, 1)
        XCTAssertNotNil(notificationsRepository.glucoseCycleConfiguration)
        XCTAssertEqual(notificationsRepository.glucoseCycleConfiguration?.dinner.hour, 19)
        XCTAssertEqual(notificationsRepository.glucoseCycleConfiguration?.bedtime.minute, 15)
        XCTAssertEqual(notificationsRepository.glucoseCycleNumberOfDays, 28)
        XCTAssertNotNil(settings.dailyCycleAnchorDate)
        // rescheduleGlucose must NOT have been called — cycle mode bypasses the standard path.
        XCTAssertEqual(notificationsRepository.enableBeforeMeal, true,
            "rescheduleGlucose was called unexpectedly — it must not run in cycle mode")
        XCTAssertEqual(notificationsRepository.enableAfterMeal2h, true,
            "rescheduleGlucose was called unexpectedly — it must not run in cycle mode")
    }

    func test_scheduleFromCurrentSettings_beforeRollover_anchorsCycleOnLogicalDay() async throws {
        let settings = UserSettings.default()
        settings.enableDailyCycleMode = true
        settings.dayRolloverMinutes = 4 * 60
        let sut = makeSUT(
            settings: settings,
            notificationsRepository: SpyNotificationsRepository(),
            clock: TestClock(date: Self.date(day: 17, hour: 1))
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(settings.dailyCycleAnchorDate, Self.date(day: 16, hour: 0))
    }

    // MARK: - Foreground refresh

    func test_refreshSchedulesIfDayChanged_whenCalendarDayChanged_reschedulesWithoutAuthorizationOrAnalytics() async {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let notificationsRepository = SpyNotificationsRepository()
        let analyticsRepository = MockAnalyticsRepository()
        let sut = makeSUT(
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository,
            clock: clock
        )
        await sut.requestAuthorizationAndSchedule()
        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 1)
        XCTAssertEqual(notificationsRepository.requestAuthorizationCallCount, 1)

        clock.date = Self.date(day: 17, hour: 8)
        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 2)
        XCTAssertEqual(notificationsRepository.requestAuthorizationCallCount, 1, "Foreground must not prompt")
        XCTAssertTrue(analyticsRepository.scheduleUpdated.isEmpty)
        XCTAssertTrue(analyticsRepository.scheduleUpdateFailed.isEmpty)
    }

    func test_refreshSchedulesIfDayChanged_whenReturningTwiceOnTheSameDay_reschedulesOnlyOnce() async {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 17, hour: 8)
        await sut.refreshSchedulesIfDayChanged()
        clock.date = Self.date(day: 17, hour: 20)
        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 2)
    }

    func test_refreshSchedulesIfDayChanged_whenSameDayAsLastScheduling_doesNothing() async {
        let clock = TestClock(date: Self.date(day: 16, hour: 7))
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 16, hour: 23)
        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 1)
    }

    func test_refreshSchedulesIfDayChanged_whenNeverScheduled_doesNothing() async {
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(
            notificationsRepository: notificationsRepository,
            clock: TestClock(date: Self.date(day: 16, hour: 10))
        )

        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 0)
        XCTAssertEqual(notificationsRepository.requestAuthorizationCallCount, 0)
    }

    func test_refreshSchedulesIfDayChanged_whenAuthorizationDenied_doesNothing() async {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let notificationsRepository = SpyNotificationsRepository()
        notificationsRepository.requestAuthorizationResult = false
        let sut = makeSUT(notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 17, hour: 8)
        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 0)
    }

    func test_refreshSchedulesIfDayChanged_afterSettingsSaveOnNewDay_isNotRepeated() async throws {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 17, hour: 8)
        try await sut.scheduleFromCurrentSettings()
        await sut.refreshSchedulesIfDayChanged()

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 2)
    }

    // MARK: - Overlapping runs

    func test_scheduleFromCurrentSettings_duringRefresh_runsAfterItAndAppliesLatestSettings() async throws {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let settings = UserSettings.default()
        settings.bedtimeSlotEnabled = true
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(settings: settings, notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 17, hour: 8)
        notificationsRepository.suspendsNextReschedule = true
        let refresh = Task { await sut.refreshSchedulesIfDayChanged() }
        await notificationsRepository.waitUntilRescheduleIsSuspended()

        settings.bedtimeSlotEnabled = false
        var save: Task<Void, Error>?
        // Both run on the main actor, so the test resumes only after the save has suspended.
        await withCheckedContinuation { started in
            save = Task {
                started.resume()
                try await sut.scheduleFromCurrentSettings()
            }
        }
        XCTAssertEqual(notificationsRepository.rescheduleCallCount, 2, "The save must wait for the refresh")

        notificationsRepository.resumeSuspendedReschedule()
        await refresh.value
        try await save?.value

        XCTAssertEqual(notificationsRepository.rescheduleCallCount, 3)
        XCTAssertEqual(notificationsRepository.maxConcurrentRescheduleCount, 1)
        XCTAssertNil(notificationsRepository.bedtimeTime)
    }

    func test_refreshSchedulesIfDayChanged_whenCalledConcurrently_reschedulesOnlyOnce() async {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let notificationsRepository = SpyNotificationsRepository()
        let sut = makeSUT(notificationsRepository: notificationsRepository, clock: clock)
        await sut.requestAuthorizationAndSchedule()

        clock.date = Self.date(day: 17, hour: 8)
        notificationsRepository.suspendsNextReschedule = true
        let first = Task { await sut.refreshSchedulesIfDayChanged() }
        await notificationsRepository.waitUntilRescheduleIsSuspended()
        var second: Task<Void, Never>?
        await withCheckedContinuation { started in
            second = Task {
                started.resume()
                await sut.refreshSchedulesIfDayChanged()
            }
        }

        notificationsRepository.resumeSuspendedReschedule()
        await first.value
        await second?.value

        XCTAssertEqual(notificationsRepository.rescheduleCallCount, 2)
    }

    // MARK: - Completed slots

    func test_scheduling_passesSlotsThatAlreadyHaveAValueToTheRepository() async throws {
        let clock = TestClock(date: Self.date(day: 16, hour: 10))
        let measurements = MockMeasurementsRepository()
        try await measurements.insertBP(BPMeasurement(timestamp: Self.date(day: 16, hour: 9), systolic: 120, diastolic: 80, pulse: 60))
        let settingsRepository = FixedSettingsRepository(settings: UserSettings.default())
        let notificationsRepository = SpyNotificationsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: MockAnalyticsRepository(),
            todayOverviewUseCase: GetTodayOverviewUseCase(
                measurementsRepository: measurements,
                settingsRepository: settingsRepository
            ),
            now: { clock.date }
        )

        try await sut.scheduleFromCurrentSettings()

        XCTAssertEqual(
            notificationsRepository.skippedSlots,
            [ScheduledReminder(kind: .bloodPressure, date: Self.date(day: 16, hour: 9))]
        )
    }

    func test_scheduling_pastMidnight_passesAfterMealSlotOfPreviousDayThatHasAValue() async throws {
        let skipped = try await skippedSlotsPastMidnight(logging: GlucoseMeasurement(
            timestamp: Self.date(day: 16, hour: 23),
            value: 6.1,
            unit: .mmolL,
            measurementType: .afterMeal2h,
            mealSlot: .dinner
        ))

        XCTAssertTrue(skipped.contains(Self.afterDinnerSlot(day: 17, hour: 0, minute: 30)))
    }

    func test_scheduling_pastMidnight_whenMovedAfterMealReminderHasFired_passesPlannedTime() async throws {
        // Dinner is at 22:30; a before-meal value at 21:00 moves the after-meal reminder to 23:00.
        let skipped = try await skippedSlotsPastMidnight(logging: GlucoseMeasurement(
            timestamp: Self.date(day: 16, hour: 21),
            value: 5.4,
            unit: .mmolL,
            measurementType: .beforeMeal,
            mealSlot: .dinner
        ))

        XCTAssertTrue(skipped.contains(Self.afterDinnerSlot(day: 17, hour: 0, minute: 30)))
    }

    func test_scheduling_beforeRollover_whenMovedAfterMealReminderHasFired_passesPlannedTime() async throws {
        // With a 04:00 rollover, 00:10 still belongs to the logical day of the 22:30 dinner.
        let skipped = try await skippedSlotsPastMidnight(
            logging: GlucoseMeasurement(
                timestamp: Self.date(day: 16, hour: 21),
                value: 5.4,
                unit: .mmolL,
                measurementType: .beforeMeal,
                mealSlot: .dinner
            ),
            dayRolloverMinutes: 240,
            now: Self.date(day: 17, hour: 0, minute: 10)
        )

        XCTAssertTrue(skipped.contains(Self.afterDinnerSlot(day: 17, hour: 0, minute: 30)))
    }

    func test_scheduling_sameDay_whenMovedAfterMealReminderHasFired_passesPlannedTime() async throws {
        // A before-meal value at 17:30 moves the 21:00 after-meal reminder to 19:30.
        let skipped = try await skippedSlotsPastMidnight(
            logging: GlucoseMeasurement(
                timestamp: Self.date(day: 16, hour: 17, minute: 30),
                value: 5.4,
                unit: .mmolL,
                measurementType: .beforeMeal,
                mealSlot: .dinner
            ),
            dinnerHour: 19,
            dinnerMinute: 0,
            now: Self.date(day: 16, hour: 20)
        )

        XCTAssertTrue(skipped.contains(Self.afterDinnerSlot(day: 16, hour: 21, minute: 0)))
    }

    func test_scheduleFromCurrentSettings_whenSettingsLoadFails_doesNotLogAnalytics() async {
        let settings = UserSettings.default()
        let settingsRepository = FixedSettingsRepository(settings: settings)
        settingsRepository.error = TestError.forced
        let notificationsRepository = SpyNotificationsRepository()
        let analyticsRepository = MockAnalyticsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository
        )

        await XCTAssertThrowsErrorAsync(try await sut.scheduleFromCurrentSettings())

        XCTAssertEqual(notificationsRepository.cancelAllExceptOneOffRequestsCount, 0)
        XCTAssertTrue(analyticsRepository.scheduleUpdated.isEmpty)
        XCTAssertEqual(analyticsRepository.scheduleUpdateFailed.count, 2)
    }

    // MARK: - Helpers

    private func makeSUT(
        settings: UserSettings = UserSettings.default(),
        notificationsRepository: SpyNotificationsRepository,
        analyticsRepository: MockAnalyticsRepository = MockAnalyticsRepository(),
        clock: TestClock
    ) -> UpdateSchedulesUseCase {
        UpdateSchedulesUseCase(
            settingsRepository: FixedSettingsRepository(settings: settings),
            notificationsRepository: notificationsRepository,
            analyticsRepository: analyticsRepository,
            now: { clock.date }
        )
    }

    /// Slots the use case excludes when it schedules at `now` after `measurement`; by default on
    /// 17 February at 00:00, past midnight of the day with a 22:30 dinner.
    private func skippedSlotsPastMidnight(
        logging measurement: GlucoseMeasurement,
        dinnerHour: Int = 22,
        dinnerMinute: Int = 30,
        dayRolloverMinutes: Int = 0,
        now: Date = date(day: 17, hour: 0)
    ) async throws -> [ScheduledReminder] {
        let settings = UserSettings.default()
        settings.dinnerHour = dinnerHour
        settings.dinnerMinute = dinnerMinute
        settings.dayRolloverMinutes = dayRolloverMinutes
        let measurements = MockMeasurementsRepository()
        try await measurements.insertGlucose(measurement)
        let settingsRepository = FixedSettingsRepository(settings: settings)
        let notificationsRepository = SpyNotificationsRepository()
        let sut = UpdateSchedulesUseCase(
            settingsRepository: settingsRepository,
            notificationsRepository: notificationsRepository,
            analyticsRepository: MockAnalyticsRepository(),
            todayOverviewUseCase: GetTodayOverviewUseCase(
                measurementsRepository: measurements,
                settingsRepository: settingsRepository
            ),
            now: { now }
        )

        try await sut.scheduleFromCurrentSettings()

        return notificationsRepository.skippedSlots
    }

    private static func afterDinnerSlot(day: Int, hour: Int, minute: Int) -> ScheduledReminder {
        ScheduledReminder(
            kind: .glucose(mealSlot: .dinner, measurementType: .afterMeal2h),
            date: date(day: day, hour: hour, minute: minute)
        )
    }

    private static func date(day: Int, hour: Int, minute: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 2, day: day, hour: hour, minute: minute)) ?? Date()
    }
}

@MainActor
private final class TestClock {
    var date: Date

    init(date: Date) {
        self.date = date
    }
}

@MainActor
private final class FixedSettingsRepository: SettingsRepository {
    var settings: UserSettings
    var error: Error?

    init(settings: UserSettings) {
        self.settings = settings
    }

    func getOrCreate() async throws -> UserSettings {
        if let error {
            throw error
        }
        return settings
    }

    func save(_ settings: UserSettings) async throws {
        self.settings = settings
    }

    func update(_ settings: UserSettings) async throws {
        self.settings = settings
    }
}

// @MainActor: all mutable state is confined to the main actor.
// Replacing @unchecked Sendable — actor isolation provides the same Sendable guarantee
// without suppressing the data-race checker.
@MainActor
private final class SpyNotificationsRepository: NotificationsRepository {
    var requestAuthorizationResult = true
    private(set) var requestAuthorizationCallCount = 0
    private(set) var cancelAllCount = 0
    private(set) var cancelAllExceptOneOffRequestsCount = 0
    private(set) var bpTimes: [Int] = []
    private(set) var bpActiveWeekdays: Set<Int> = []
    private(set) var glucoseBreakfast = DateComponents()
    private(set) var glucoseLunch = DateComponents()
    private(set) var glucoseDinner = DateComponents()
    // Mutable (not private(set)) so tests can pre-set values before the act step.
    var enableBeforeMeal = false
    var enableAfterMeal2h = false
    private(set) var bedtimeTime: DateComponents?
    private(set) var rescheduleGlucoseCycleCallCount = 0
    private(set) var glucoseCycleConfiguration: GlucoseCycleConfiguration?
    private(set) var glucoseCycleStartDate: Date?
    private(set) var glucoseCycleNumberOfDays: Int?
    private(set) var skippedSlots: [ScheduledReminder] = []
    /// Makes the next `rescheduleReminders` call wait for `resumeSuspendedReschedule()`.
    var suspendsNextReschedule = false
    private(set) var rescheduleCallCount = 0
    private(set) var maxConcurrentRescheduleCount = 0
    private var runningRescheduleCount = 0
    private var suspendedReschedule: CheckedContinuation<Void, Never>?
    private var suspensionObserver: CheckedContinuation<Void, Never>?

    func waitUntilRescheduleIsSuspended() async {
        guard suspendedReschedule == nil else { return }
        await withCheckedContinuation { suspensionObserver = $0 }
    }

    func resumeSuspendedReschedule() {
        suspendedReschedule?.resume()
        suspendedReschedule = nil
    }

    func rescheduleReminders(
        bloodPressure: BloodPressureSchedule?,
        glucose: GlucoseSchedule?,
        skipping completedSlots: [ScheduledReminder]
    ) async throws {
        rescheduleCallCount += 1
        runningRescheduleCount += 1
        maxConcurrentRescheduleCount = max(maxConcurrentRescheduleCount, runningRescheduleCount)
        defer { runningRescheduleCount -= 1 }
        if suspendsNextReschedule {
            suspendsNextReschedule = false
            await withCheckedContinuation { continuation in
                suspendedReschedule = continuation
                suspensionObserver?.resume()
                suspensionObserver = nil
            }
        }
        // Recorded after the suspension: the run that finishes last defines the schedule.
        skippedSlots = completedSlots
        if let bloodPressure {
            try await rescheduleBloodPressure(
                times: bloodPressure.times,
                activeWeekdays: bloodPressure.activeWeekdays,
                dayRolloverMinutes: bloodPressure.dayRolloverMinutes
            )
        }
        if let glucose {
            try await rescheduleGlucose(glucose, startingAt: Date())
        }
    }

    func requestAuthorization() async throws -> Bool {
        requestAuthorizationCallCount += 1
        return requestAuthorizationResult
    }

    func hasPendingNotificationRequests() async -> Bool { false }

    func scheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws {
        bpTimes = times
        bpActiveWeekdays = activeWeekdays
    }

    func cancelBloodPressure() async {}

    func rescheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws {
        bpTimes = times
        bpActiveWeekdays = activeWeekdays
    }

    func scheduleGlucoseBeforeMeal(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws {}

    func scheduleGlucoseAfterMeal2h(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws {}

    func scheduleGlucoseBedtime(isEnabled: Bool, time: DateComponents?, dayRolloverMinutes: Int) async throws {}

    func cancelGlucose() async {}

    func rescheduleGlucose(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        enableBeforeMeal: Bool,
        enableAfterMeal2h: Bool,
        bedtimeTime: DateComponents?,
        dayRolloverMinutes: Int
    ) async throws {
        glucoseBreakfast = breakfast
        glucoseLunch = lunch
        glucoseDinner = dinner
        self.enableBeforeMeal = enableBeforeMeal
        self.enableAfterMeal2h = enableAfterMeal2h
        self.bedtimeTime = bedtimeTime
    }

    func rescheduleGlucoseCycle(
        configuration: GlucoseCycleConfiguration,
        startDate: Date,
        numberOfDays: Int,
        dayRolloverMinutes: Int
    ) async throws {
        rescheduleGlucoseCycleCallCount += 1
        glucoseCycleConfiguration = configuration
        glucoseCycleStartDate = startDate
        glucoseCycleNumberOfDays = numberOfDays
    }

    func scheduleOneOff(
        at date: Date,
        identifier: String,
        title: String,
        body: String,
        categoryIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) async {}

    func snooze(
        originalIdentifier: String,
        minutes: Int,
        title: String,
        body: String,
        categoryIdentifier: String,
        mealSlotRawValue: String?,
        measurementTypeRawValue: String?
    ) async {}

    func cancel(withIdentifier id: String) async {}

    func cancelPlannedBloodPressureNotification(at scheduledDate: Date) async {}

    func cancelPlannedGlucoseNotification(measurementType: GlucoseMeasurementType, mealSlot: MealSlot, at scheduledDate: Date) async {}

    func scheduledReminders(on day: Date) async -> [ScheduledReminder] { [] }

    func cancelAll() async {
        cancelAllCount += 1
    }

    func cancelAllExceptOneOffRequests() async {
        cancelAllExceptOneOffRequestsCount += 1
    }
}
