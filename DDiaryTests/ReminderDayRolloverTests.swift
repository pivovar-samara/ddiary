import XCTest
import UserNotifications
@testable import DDiary

/// Planned reminders must ring at the date and time of the Today screen's slots, whatever the day
/// rollover is. Each test compares the scheduler's requests with `GetTodayOverviewUseCase`.
@MainActor
final class ReminderDayRolloverTests: XCTestCase {
    // 2027-03-01 is a Monday.
    private let rollovers = [0, 4 * 60]

    func test_bloodPressureOnSelectedWeekdays_matchesTodaySlots() async throws {
        for rollover in rollovers {
            let settings = makeSettings(rollover: rollover)
            settings.bpTimes = [60, 9 * 60, 23 * 60 + 30]
            settings.bpActiveWeekdays = [2, 4]
            settings.enableBeforeMeal = false
            settings.enableAfterMeal2h = false
            settings.bedtimeSlotEnabled = false

            for now in try [date(day: 1, hour: 12), date(day: 2, hour: 0, minute: 30)] {
                try await assertRemindersMatchToday(settings: settings, now: now, days: 8)
            }
        }
    }

    func test_dailyGlucose_matchesTodaySlots() async throws {
        for rollover in rollovers {
            let settings = makeSettings(rollover: rollover)
            settings.bpTimes = []
            settings.breakfastHour = 3
            settings.dinnerHour = 23
            settings.bedtimeSlotEnabled = true
            settings.bedtimeHour = 1

            for now in try [date(day: 1, hour: 12), date(day: 2, hour: 0, minute: 30)] {
                try await assertRemindersMatchToday(settings: settings, now: now, days: 6)
            }
        }
    }

    func test_cycleGlucose_allFourSteps_matchesTodaySlots() async throws {
        for rollover in rollovers {
            let settings = try makeCycleSettings(rollover: rollover)

            for now in try [date(day: 1, hour: 0, minute: 30), date(day: 2, hour: 0, minute: 30)] {
                try await assertRemindersMatchToday(settings: settings, now: now, days: 8)
            }
        }
    }

    func test_bloodPressureMondaySlotBeforeRollover_ringsOnTuesday() async throws {
        let settings = makeSettings(rollover: 4 * 60)
        settings.bpTimes = [60]
        settings.bpActiveWeekdays = [2]
        settings.enableBeforeMeal = false
        settings.enableAfterMeal2h = false

        let center = try await schedule(settings: settings, now: date(day: 1, hour: 12), days: 7)

        XCTAssertEqual(Set(center.pendingRequests.keys), ["ddiary.bp.d20270302.0100"])
    }

    func test_scheduledPastMidnight_keepsRemainingSlotsOfPreviousLogicalDay() async throws {
        let settings = makeSettings(rollover: 4 * 60)
        settings.bpTimes = [60]
        settings.bedtimeSlotEnabled = true
        settings.bedtimeHour = 1
        settings.dinnerHour = 23

        let center = try await schedule(settings: settings, now: date(day: 2, hour: 0, minute: 30), days: 2)

        XCTAssertNotNil(center.pendingRequests["ddiary.bp.d20270302.0100"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.bedtime.d20270302.0100"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20270302.0100"])
    }

    func test_cancelSlotBeforeRollover_removesExactlyItsReminder() async throws {
        let settings = makeSettings(rollover: 4 * 60)
        settings.bpTimes = [60]
        settings.bedtimeSlotEnabled = true
        settings.bedtimeHour = 1
        let now = try date(day: 2, hour: 0, minute: 30)
        let center = try await schedule(settings: settings, now: now, days: 2)
        let repository = UserNotificationsRepository(center: center, now: { now })
        let overview = await makeTodayUseCase(settings: settings).compute(today: now)
        let bpSlot = try XCTUnwrap(overview.bpSlots.first)
        let bedtime = try XCTUnwrap(overview.glucoseSlots.first { $0.measurementType == .bedtime })
        let before = Set(center.pendingRequests.keys)

        await repository.cancelPlannedBloodPressureNotification(at: bpSlot.date)
        await repository.cancelPlannedGlucoseNotification(
            measurementType: .bedtime,
            mealSlot: .none,
            at: bedtime.date
        )

        XCTAssertEqual(
            before.subtracting(center.pendingRequests.keys),
            ["ddiary.bp.d20270302.0100", "ddiary.glucose.bedtime.d20270302.0100"]
        )
    }

    func test_settingsConveniences_passDayRollover() async throws {
        let settings = makeSettings(rollover: 4 * 60)
        settings.bpTimes = [60]
        settings.bpActiveWeekdays = [2]
        settings.enableBeforeMeal = false
        settings.enableAfterMeal2h = false
        settings.bedtimeSlotEnabled = true
        settings.bedtimeHour = 1
        let center = FakeNotificationCenter()
        let now = try date(day: 2, hour: 0, minute: 30)
        let repository = UserNotificationsRepository(center: center, now: { now }, schedulingWindowDays: 1)

        try await repository.scheduleBPNotifications(settings: settings)
        try await repository.scheduleGlucoseNotifications(settings: settings)

        XCTAssertEqual(
            Set(center.pendingRequests.keys),
            ["ddiary.bp.d20270302.0100", "ddiary.glucose.bedtime.d20270302.0100"]
        )
    }

    // MARK: - Helpers

    private struct Reminder: Hashable {
        let identifierPrefix: String
        let mealSlot: String
        let date: Date
    }

    /// Asserts that the pending requests are exactly the upcoming Today slots of the logical days the
    /// scheduler covers: `days` of them from the current one, plus what is left of the previous one.
    private func assertRemindersMatchToday(
        settings: UserSettings,
        now: Date,
        days: Int,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let calendar = Calendar.current
        let center = try await schedule(settings: settings, now: now, days: days)
        let planned = try center.pendingRequests.values.map { request in
            let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
            let prefix = [
                UserNotificationsRepository.IDs.bpPrefix,
                UserNotificationsRepository.IDs.glucoseBeforePrefix,
                UserNotificationsRepository.IDs.glucoseAfterPrefix,
                UserNotificationsRepository.IDs.glucoseBedtimePrefix,
            ].first { request.identifier.hasPrefix($0) }
            return Reminder(
                identifierPrefix: try XCTUnwrap(prefix),
                mealSlot: request.content.userInfo["mealSlot"] as? String ?? "",
                date: try XCTUnwrap(calendar.date(from: trigger.dateComponents))
            )
        }

        let useCase = makeTodayUseCase(settings: settings)
        let logicalToday = DayBoundary(rolloverMinutes: settings.dayRolloverMinutes).logicalDay(containing: now)
        var expected: [Reminder] = []
        for offset in -1..<days {
            let day = try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: logicalToday))
            // Noon belongs to the same logical day with every rollover used here.
            let noon = try XCTUnwrap(calendar.date(byAdding: .hour, value: 12, to: day))
            let overview = await useCase.compute(today: noon)
            expected += overview.bpSlots.map {
                Reminder(identifierPrefix: UserNotificationsRepository.IDs.bpPrefix, mealSlot: "", date: $0.date)
            }
            expected += overview.glucoseSlots.map { slot in
                Reminder(
                    identifierPrefix: prefix(for: slot.measurementType),
                    mealSlot: slot.mealSlot.rawValue,
                    date: slot.date
                )
            }
        }

        let upcoming = Set(expected.filter { $0.date > now })
        let message = "rollover \(settings.dayRolloverMinutes), now \(now)"
        XCTAssertFalse(upcoming.isEmpty, message, file: file, line: line)
        XCTAssertEqual(Set(planned), upcoming, message, file: file, line: line)
    }

    private func schedule(settings: UserSettings, now: Date, days: Int) async throws -> FakeNotificationCenter {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center, now: { now }, schedulingWindowDays: days)
        try await repository.scheduleAllNotifications(settings: settings)
        XCTAssertLessThan(center.pendingRequests.count, 64, "The system limit must not cut the comparison")
        return center
    }

    private func prefix(for measurementType: GlucoseMeasurementType) -> String {
        switch measurementType {
        case .beforeMeal: UserNotificationsRepository.IDs.glucoseBeforePrefix
        case .afterMeal2h: UserNotificationsRepository.IDs.glucoseAfterPrefix
        case .bedtime: UserNotificationsRepository.IDs.glucoseBedtimePrefix
        }
    }

    private func makeTodayUseCase(settings: UserSettings) -> GetTodayOverviewUseCase {
        GetTodayOverviewUseCase(
            measurementsRepository: MockMeasurementsRepository(),
            settingsRepository: ReminderSettingsRepository(settings: settings)
        )
    }

    private func makeSettings(rollover: Int) -> UserSettings {
        let settings = UserSettings.default()
        settings.dayRolloverMinutes = rollover
        settings.enableDailyCycleMode = false
        settings.enableBeforeMeal = true
        settings.enableAfterMeal2h = true
        settings.bpActiveWeekdays = Set(1...7)
        return settings
    }

    /// Cycle anchored on Monday, with every step but lunch reaching before a 04:00 rollover.
    private func makeCycleSettings(rollover: Int) throws -> UserSettings {
        let settings = makeSettings(rollover: rollover)
        settings.enableDailyCycleMode = true
        settings.dailyCycleAnchorDate = try date(day: 1, hour: 0)
        settings.bpTimes = []
        settings.breakfastHour = 1
        settings.dinnerHour = 23
        settings.bedtimeSlotEnabled = true
        settings.bedtimeHour = 1
        return settings
    }

    private func date(day: Int, hour: Int, minute: Int = 0) throws -> Date {
        let components = DateComponents(year: 2027, month: 3, day: day, hour: hour, minute: minute)
        return try XCTUnwrap(Calendar.current.date(from: components))
    }
}

@MainActor
private final class ReminderSettingsRepository: SettingsRepository {
    private let settings: UserSettings

    init(settings: UserSettings) {
        self.settings = settings
    }

    func getOrCreate() async throws -> UserSettings { settings }

    func save(_ settings: UserSettings) async throws {}

    func update(_ settings: UserSettings) async throws {}
}
