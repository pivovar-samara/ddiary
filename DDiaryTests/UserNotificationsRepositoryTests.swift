import XCTest
import UserNotifications
@testable import DDiary

// @MainActor: FakeNotificationCenter is main-actor-confined.
// Tests must run serially on the main actor to avoid data races on its mutable state.
@MainActor
final class UserNotificationsRepositoryTests: XCTestCase {
    func test_parseAction_treatsDefaultTapAsEnter() {
        XCTAssertEqual(
            UserNotificationsRepository.parseAction(actionIdentifier: UNNotificationDefaultActionIdentifier),
            .enter
        )
        XCTAssertEqual(
            UserNotificationsRepository.parseAction(actionIdentifier: UserNotificationsRepository.IDs.enterAction),
            .enter
        )
    }

    func test_parseAction_legacyMoveActionsAreIgnored() {
        XCTAssertNil(UserNotificationsRepository.parseAction(actionIdentifier: "ddiary.action.move.lunch"))
        XCTAssertNil(UserNotificationsRepository.parseAction(actionIdentifier: "ddiary.action.move.dinner"))
    }

    func test_registerCategories_setsAllExpectedCategories() {
        let center = FakeNotificationCenter()

        UserNotificationsRepository.registerCategories(center: center)

        let identifiers = Set(center.categories.map(\.identifier))
        XCTAssertEqual(identifiers, Set([
            UserNotificationsRepository.IDs.bpCategory,
            UserNotificationsRepository.IDs.glucoseBeforeCategory,
            UserNotificationsRepository.IDs.glucoseAfterCategory,
            UserNotificationsRepository.IDs.glucoseBedtimeCategory
        ]))
        let beforeCategory = center.categories.first {
            $0.identifier == UserNotificationsRepository.IDs.glucoseBeforeCategory
        }
        let beforeActionIdentifiers = Set(beforeCategory?.actions.map(\.identifier) ?? [])
        XCTAssertFalse(beforeActionIdentifiers.contains("ddiary.action.move.lunch"))
        XCTAssertFalse(beforeActionIdentifiers.contains("ddiary.action.move.dinner"))
    }

    func test_scheduleBloodPressure_createsRequestsForEachWeekdayAndTime() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 4
        )

        try await repository.scheduleBloodPressure(times: [540, 1260], activeWeekdays: [2, 4], dayRolloverMinutes: 0)

        let ids = Set(center.pendingRequests.keys)
        XCTAssertEqual(ids, Set([
            "ddiary.bp.d20260216.0900",
            "ddiary.bp.d20260216.2100",
            "ddiary.bp.d20260218.0900",
            "ddiary.bp.d20260218.2100"
        ]))
        XCTAssertEqual(center.pendingRequests.count, 4)

        let request = try XCTUnwrap(center.pendingRequests["ddiary.bp.d20260216.0900"])
        XCTAssertEqual(request.content.categoryIdentifier, UserNotificationsRepository.IDs.bpCategory)
        XCTAssertEqual(request.content.title, L10n.notificationBPTitle)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.year, 2026)
        XCTAssertEqual(trigger.dateComponents.month, 2)
        XCTAssertEqual(trigger.dateComponents.day, 16)
        XCTAssertEqual(trigger.dateComponents.hour, 9)
        XCTAssertEqual(trigger.dateComponents.minute, 0)
    }

    func test_scheduleBloodPressure_ignoresInvalidWeekdayValues() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 2
        )

        try await repository.scheduleBloodPressure(times: [540], activeWeekdays: [0, 2, 8], dayRolloverMinutes: 0)

        XCTAssertEqual(Set(center.pendingRequests.keys), ["ddiary.bp.d20260216.0900"])
    }

    func test_scheduleBloodPressure_capsWindowToStayWithinPendingLimit() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 0, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 28
        )

        try await repository.scheduleBloodPressure(
            times: [60, 180, 360, 540, 720, 900, 1080, 1260],
            activeWeekdays: Set(1...7),
            dayRolloverMinutes: 0
        )

        XCTAssertEqual(center.pendingRequests.count, 64)
    }

    func test_scheduleGlucoseBeforeMeal_attachesQuickEntryMetadata() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 1
        )

        try await repository.scheduleGlucoseBeforeMeal(
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 19, minute: 0),
            isEnabled: true,
            dayRolloverMinutes: 0
        )

        let request = try XCTUnwrap(
            center.pendingRequests.values.first {
                $0.content.title == L10n.notificationGlucoseBeforeLunchTitle
            }
        )
        XCTAssertEqual(
            request.content.userInfo["mealSlot"] as? String,
            MealSlot.lunch.rawValue
        )
        XCTAssertEqual(
            request.content.userInfo["measurementType"] as? String,
            GlucoseMeasurementType.beforeMeal.rawValue
        )
    }

    func test_rescheduleGlucose_removesExistingPrefixedRequestsAndSchedulesEnabledKindsOnly() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 1
        )

        center.pendingRequests["ddiary.glucose.before.legacy"] = makeRequest(id: "ddiary.glucose.before.legacy")
        center.pendingRequests["ddiary.glucose.after.legacy"] = makeRequest(id: "ddiary.glucose.after.legacy")
        center.pendingRequests["ddiary.glucose.bedtime.legacy"] = makeRequest(id: "ddiary.glucose.bedtime.legacy")
        center.pendingRequests["ddiary.bp.legacy"] = makeRequest(id: "ddiary.bp.legacy")
        center.deliveredIdentifiers = [
            "ddiary.glucose.before.legacy",
            "ddiary.glucose.after.legacy",
            "ddiary.glucose.bedtime.legacy",
            "ddiary.bp.legacy"
        ]

        try await repository.rescheduleGlucose(
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 19, minute: 0),
            enableBeforeMeal: true,
            enableAfterMeal2h: false,
            bedtimeTime: DateComponents(hour: 22, minute: 15),
            dayRolloverMinutes: 0
        )

        XCTAssertNotNil(center.pendingRequests["ddiary.bp.legacy"])
        XCTAssertFalse(center.pendingRequests.keys.contains("ddiary.glucose.before.legacy"))
        XCTAssertFalse(center.pendingRequests.keys.contains("ddiary.glucose.after.legacy"))
        XCTAssertFalse(center.pendingRequests.keys.contains("ddiary.glucose.bedtime.legacy"))

        let beforeCount = center.pendingRequests.values.filter {
            $0.content.categoryIdentifier == UserNotificationsRepository.IDs.glucoseBeforeCategory
        }.count
        let afterCount = center.pendingRequests.values.filter {
            $0.content.categoryIdentifier == UserNotificationsRepository.IDs.glucoseAfterCategory
        }.count
        let bedtimeCount = center.pendingRequests.values.filter {
            $0.content.categoryIdentifier == UserNotificationsRepository.IDs.glucoseBedtimeCategory
        }.count
        XCTAssertEqual(beforeCount, 3)
        XCTAssertEqual(afterCount, 0)
        XCTAssertEqual(bedtimeCount, 1)

        let removedPending = Set(center.removedPendingIdentifiers.flatMap { $0 })
        XCTAssertTrue(removedPending.contains("ddiary.glucose.before.legacy"))
        XCTAssertTrue(removedPending.contains("ddiary.glucose.after.legacy"))
        XCTAssertTrue(removedPending.contains("ddiary.glucose.bedtime.legacy"))

        XCTAssertTrue(
            center.removedDeliveredIdentifiers.flatMap { $0 }.isEmpty,
            "A reschedule must leave delivered reminders to removeDeliveredNotifications(notMatching:)"
        )
    }

    func test_rescheduleGlucose_capsWindowUsingRemainingPendingCapacity() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 28
        )

        for index in 0..<56 {
            center.pendingRequests["ddiary.bp.preexisting.\(index)"] = makeRequest(id: "ddiary.bp.preexisting.\(index)")
        }

        try await repository.rescheduleGlucose(
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 19, minute: 0),
            enableBeforeMeal: true,
            enableAfterMeal2h: true,
            bedtimeTime: DateComponents(hour: 22, minute: 15),
            dayRolloverMinutes: 0
        )

        let glucoseIDs = Set(center.pendingRequests.keys.filter { $0.hasPrefix("ddiary.glucose.") })
        XCTAssertEqual(
            glucoseIDs,
            Set([
                "ddiary.glucose.before.d20260216.0800",
                "ddiary.glucose.before.d20260216.1300",
                "ddiary.glucose.before.d20260216.1900",
                "ddiary.glucose.after.d20260216.1000",
                "ddiary.glucose.after.d20260216.1500",
                "ddiary.glucose.after.d20260216.2100",
                "ddiary.glucose.bedtime.d20260216.2215"
            ])
        )
        XCTAssertEqual(center.pendingRequests.count, 63)
    }

    // MARK: - Joint BP + glucose scheduling (scheduleAllNotifications)

    func test_scheduleAll_defaultSettingsAtMorning_plansBothKindsForAtLeastSevenDays() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertLessThanOrEqual(center.pendingRequests.count, 64)
        let bpDays = scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow)
        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        XCTAssertGreaterThanOrEqual(bpDays.count, 7)
        XCTAssertGreaterThanOrEqual(glucoseDays.count, 7)
        XCTAssertEqual(bpDays.first, 0, "Today is counted")
        XCTAssertEqual(glucoseDays.first, 0, "Today is counted")
        XCTAssertLessThanOrEqual(abs((bpDays.last ?? 0) - (glucoseDays.last ?? 0)), 1)
    }

    func test_scheduleAll_defaultSettingsAtNight_plansGlucoseForTomorrowAndFollowingDays() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 22, minute: 30)

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertLessThanOrEqual(center.pendingRequests.count, 64)
        let bpDays = scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow)
        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        XCTAssertEqual(glucoseDays.first, 1)
        XCTAssertGreaterThanOrEqual(glucoseDays.count, 7)
        XCTAssertGreaterThanOrEqual(bpDays.count, 7)
        XCTAssertLessThanOrEqual(abs((bpDays.last ?? 0) - (glucoseDays.last ?? 0)), 1)
    }

    func test_scheduleAll_threeBPTimesPerDay_glucoseCoversTheSameDays() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.bpTimes = [8 * 60 + 30, 14 * 60, 21 * 60]

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertLessThanOrEqual(center.pendingRequests.count, 64)
        let bpDays = scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow)
        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        XCTAssertFalse(glucoseDays.isEmpty)
        XCTAssertGreaterThanOrEqual(glucoseDays.count, 6)
        XCTAssertEqual(bpDays.first, glucoseDays.first)
        XCTAssertLessThanOrEqual(abs((bpDays.last ?? 0) - (glucoseDays.last ?? 0)), 1)
    }

    func test_scheduleAll_cycleMode_sharesLimitAndStaysWithinFourWeeks() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.enableDailyCycleMode = true
        settings.dailyCycleAnchorDate = Calendar.current.startOfDay(for: referenceNow)
        settings.bpTimes = [8 * 60 + 30, 14 * 60, 21 * 60]

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertLessThanOrEqual(center.pendingRequests.count, 64)
        let bpDays = scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow)
        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        XCTAssertFalse(bpDays.isEmpty)
        XCTAssertFalse(glucoseDays.isEmpty)
        XCTAssertLessThan(max(bpDays.last ?? 0, glucoseDays.last ?? 0), 28)
        XCTAssertLessThanOrEqual(abs((bpDays.last ?? 0) - (glucoseDays.last ?? 0)), 1)
    }

    func test_scheduleAll_cycleModeWithFewReminders_horizonIsCappedAtFourWeeks() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.enableDailyCycleMode = true
        settings.dailyCycleAnchorDate = Calendar.current.startOfDay(for: referenceNow)
        settings.bpTimes = []

        try await repository.scheduleAllNotifications(settings: settings)

        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        XCTAssertEqual(glucoseDays.last, 27)
        XCTAssertLessThan(center.pendingRequests.count, 64)
    }

    func test_scheduleAll_onlyBloodPressureEnabled_horizonIsLimitedOnlyByFourWeeks() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.enableBeforeMeal = false
        settings.enableAfterMeal2h = false

        try await repository.scheduleAllNotifications(settings: settings)

        let bpDays = scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow)
        XCTAssertEqual(bpDays.first, 0)
        XCTAssertEqual(bpDays.last, 27)
        XCTAssertEqual(center.pendingRequests.count, 56)
    }

    func test_scheduleAll_onlyGlucoseEnabled_usesWholeLimit() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.bpTimes = []

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertEqual(center.pendingRequests.count, 64)
        XCTAssertTrue(scheduledDayOffsets(center, prefixes: [UserNotificationsRepository.IDs.bpPrefix], from: referenceNow).isEmpty)
        XCTAssertEqual(scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow).count, 11)
    }

    func test_scheduleAll_bpOnFewWeekdays_leftoverPlacesGoToLaterDays() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        // 2026-02-16 is a Monday; BP is active on Mondays only.
        settings.bpActiveWeekdays = [2]

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertEqual(center.pendingRequests.count, 64)
        let glucoseDays = scheduledDayOffsets(center, prefixes: Self.glucosePrefixes, from: referenceNow)
        // Six glucose reminders a day plus two BP ones on Monday: more than the fixed 8-day share.
        XCTAssertGreaterThanOrEqual(glucoseDays.count, 9)
    }

    func test_scheduleAll_keepsSnoozedAndShiftedRequestsAndCountsThemInLimit() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 7, minute: 30)
        let snoozedID = "ddiary.bp.d20260216.0900.snooze.15"
        let shiftedID = "ddiary.glucose.after.shifted.lunch.d20260216.1530"
        center.pendingRequests[snoozedID] = makeRequest(id: snoozedID)
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertNotNil(center.pendingRequests[snoozedID])
        XCTAssertNotNil(center.pendingRequests[shiftedID])
        XCTAssertEqual(center.pendingRequests.count, 64)
    }

    func test_scheduleAll_withFullyOccupiedLimit_schedulesNothingNew() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 7, minute: 30)
        for index in 0..<64 {
            let id = "ddiary.bp.d20260301.0900.snooze.\(index)"
            center.pendingRequests[id] = makeRequest(id: id)
        }

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertEqual(center.pendingRequests.count, 64)
        XCTAssertTrue(center.pendingRequests.keys.allSatisfy { $0.contains(".snooze.") })
    }

    func test_scheduleAll_cycleMode_doesNotReaddAfterMealSlotWhenShiftedOneOffIsPending() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let settings = UserSettings.default()
        settings.enableDailyCycleMode = true
        settings.dailyCycleAnchorDate = Calendar.current.startOfDay(for: referenceNow)
        let shiftedID = "ddiary.glucose.after.shifted.breakfast.d20260216.1030"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260216.1000"])
        XCTAssertNotNil(center.pendingRequests[shiftedID])
    }

    func test_scheduleAll_dailyMode_doesNotReaddAfterMealSlotWhenShiftedOneOffIsPending() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 7, minute: 30)
        let shiftedID = "ddiary.glucose.after.shifted.breakfast.d20260216.1030"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260216.1000"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260216.1500"], "Other meals stay planned")
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.1000"], "Other days stay planned")
    }

    func test_scheduleAll_shiftedPastMidnight_keepsNextDaysAfterDinnerReminder() async throws {
        let center = FakeNotificationCenter()
        let referenceNow = date(2026, 2, 17, 0, 20, calendar: .current)
        let repository = UserNotificationsRepository(center: center, now: { referenceNow }, schedulingWindowDays: 28)
        let settings = UserSettings.default()
        settings.dinnerHour = 21
        settings.dinnerMinute = 0
        // Before-dinner of the 16th logged at 23:30.
        let shiftedID = "ddiary.glucose.after.shifted.dinner.d20260217.0130"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.2300"])
        XCTAssertNotNil(center.pendingRequests[shiftedID])
    }

    func test_scheduleAll_shiftedPastMidnight_replacesOnlyTheSlotOfItsMealDay() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 22, minute: 0)
        let settings = UserSettings.default()
        settings.dinnerHour = 21
        settings.dinnerMinute = 0
        // The snoozed copy stands in for the same slot as the shifted reminder itself.
        let shiftedID = "ddiary.glucose.after.shifted.dinner.d20260217.0130.snooze.15"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await repository.scheduleAllNotifications(settings: settings)

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260216.2300"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.2300"])
    }

    func test_scheduleAll_shiftedForMealLoggedAfterMidnight_replacesSlotPlannedBeforeIt() async throws {
        let center = FakeNotificationCenter()
        center.maxPendingRequests = 64
        let settings = UserSettings.default()
        settings.dinnerHour = 23
        settings.dinnerMinute = 30
        // Before-dinner of the 16th logged at 00:20 of the 17th.
        let shiftedID = "ddiary.glucose.after.shifted.dinner.d20260217.0220"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await makeRepositoryPastMidnight(center: center, minute: 30).scheduleAllNotifications(settings: settings)

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260217.0130"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260218.0130"])
        XCTAssertNotNil(center.pendingRequests[shiftedID])
    }

    func test_scheduleAll_shiftedForMealLoggedAfterMidnight_keepsSameDaysAfterDinnerReminder() async throws {
        let center = FakeNotificationCenter()
        center.maxPendingRequests = 64
        let settings = UserSettings.default()
        settings.dinnerHour = 19
        settings.dinnerMinute = 0
        let shiftedID = "ddiary.glucose.after.shifted.dinner.d20260217.0220"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await makeRepositoryPastMidnight(center: center, minute: 30).scheduleAllNotifications(settings: settings)

        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.2100"])
    }

    func test_scheduleAll_cycleModeShiftedForMealLoggedAfterMidnight_replacesSlotPlannedBeforeIt() async throws {
        let center = FakeNotificationCenter()
        center.maxPendingRequests = 64
        let settings = UserSettings.default()
        settings.dinnerHour = 23
        settings.dinnerMinute = 30
        settings.enableDailyCycleMode = true
        // Two days after the anchor, the 16th, is the dinner day of the cycle.
        settings.dailyCycleAnchorDate = date(2026, 2, 14, 0, 0, calendar: .current)
        let shiftedID = "ddiary.glucose.after.shifted.dinner.d20260217.0220"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        try await makeRepositoryPastMidnight(center: center, minute: 30).scheduleAllNotifications(settings: settings)

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260217.0130"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260221.0130"], "The next dinner day stays planned")
    }

    func test_scheduleAll_skipsSlotsThatAlreadyHaveAValue() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 7, minute: 30)
        let calendar = Calendar.current
        let day = calendar.startOfDay(for: referenceNow)
        let bpSlot = ScheduledReminder(
            kind: .bloodPressure,
            date: calendar.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
        )
        let beforeBreakfast = ScheduledReminder(
            kind: .glucose(mealSlot: .breakfast, measurementType: .beforeMeal),
            date: calendar.date(bySettingHour: 8, minute: 0, second: 0, of: day) ?? day
        )

        try await repository.scheduleAllNotifications(
            settings: UserSettings.default(),
            skipping: [bpSlot, beforeBreakfast]
        )

        XCTAssertNil(center.pendingRequests["ddiary.bp.d20260216.0900"])
        XCTAssertNil(center.pendingRequests["ddiary.glucose.before.d20260216.0800"])
        XCTAssertNotNil(center.pendingRequests["ddiary.bp.d20260216.2100"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.before.d20260216.1300"])
        XCTAssertNotNil(center.pendingRequests["ddiary.bp.d20260217.0900"])
        XCTAssertEqual(center.pendingRequests.count, 64, "Freed places go to later reminders")
    }

    func test_scheduleAll_replannedPastMidnight_keepsAfterDinnerReminderOfPreviousDay() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 20, minute: 0)
        let settings = UserSettings.default()
        settings.dinnerHour = 22
        settings.dinnerMinute = 30
        try await repository.scheduleAllNotifications(settings: settings)
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.0030"])

        try await makeRepositoryPastMidnight(center: center).scheduleAllNotifications(settings: settings)

        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.0030"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260218.0030"])
        XCTAssertNil(center.pendingRequests["ddiary.glucose.before.d20260216.2230"], "Elapsed slots stay out")
        XCTAssertEqual(center.pendingRequests.count, 64)
    }

    func test_scheduleAll_cycleModeReplannedPastMidnight_keepsAfterDinnerReminderOfPreviousDay() async throws {
        let (center, repository, referenceNow) = makeSharedLimitRepository(hour: 20, minute: 0)
        let settings = UserSettings.default()
        settings.dinnerHour = 22
        settings.dinnerMinute = 30
        settings.enableDailyCycleMode = true
        // Two days after the anchor is the dinner day of the cycle.
        settings.dailyCycleAnchorDate = Calendar.current.date(
            byAdding: .day, value: -2, to: Calendar.current.startOfDay(for: referenceNow)
        )
        try await repository.scheduleAllNotifications(settings: settings)
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.0030"])

        try await makeRepositoryPastMidnight(center: center).scheduleAllNotifications(settings: settings)

        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260217.0030"])
    }

    func test_scheduleAll_pastMidnight_skipsAfterDinnerSlotOfPreviousDayThatHasAValue() async throws {
        let center = FakeNotificationCenter()
        let settings = UserSettings.default()
        settings.dinnerHour = 22
        settings.dinnerMinute = 30
        let slot = ScheduledReminder(
            kind: .glucose(mealSlot: .dinner, measurementType: .afterMeal2h),
            date: date(2026, 2, 17, 0, 30, calendar: .current)
        )

        try await makeRepositoryPastMidnight(center: center)
            .scheduleAllNotifications(settings: settings, skipping: [slot])

        XCTAssertNil(center.pendingRequests["ddiary.glucose.after.d20260217.0030"])
        XCTAssertNotNil(center.pendingRequests["ddiary.glucose.after.d20260218.0030"])
    }

    func test_scheduleAll_removesStalePlannedRequests() async throws {
        let (center, repository, _) = makeSharedLimitRepository(hour: 7, minute: 30)
        center.pendingRequests["ddiary.bp.legacy"] = makeRequest(id: "ddiary.bp.legacy")
        center.pendingRequests["ddiary.glucose.before.legacy"] = makeRequest(id: "ddiary.glucose.before.legacy")

        try await repository.scheduleAllNotifications(settings: UserSettings.default())

        XCTAssertNil(center.pendingRequests["ddiary.bp.legacy"])
        XCTAssertNil(center.pendingRequests["ddiary.glucose.before.legacy"])
        XCTAssertEqual(center.pendingRequests.count, 64)
    }

    func test_cancelPlannedGlucoseNotification_cycleIdentifier_removesPendingAndDelivered() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let scheduledDate = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 8, minute: 0)
        ) ?? Date()
        let cycleID = self.cycleID(
            prefix: UserNotificationsRepository.IDs.glucoseBeforePrefix,
            day: scheduledDate,
            hour: 8,
            minute: 0,
            calendar: calendar
        )
        center.pendingRequests[cycleID] = makeRequest(id: cycleID)
        center.deliveredIdentifiers = [cycleID]

        await repository.cancelPlannedGlucoseNotification(
            measurementType: .beforeMeal,
            mealSlot: .breakfast,
            at: scheduledDate
        )

        XCTAssertNil(center.pendingRequests[cycleID])
        XCTAssertTrue(Set(center.removedPendingIdentifiers.flatMap { $0 }).contains(cycleID))
        XCTAssertTrue(Set(center.removedDeliveredIdentifiers.flatMap { $0 }).contains(cycleID))
    }

    func test_cancelPlannedGlucoseNotification_repeatingIdentifier_removesPendingAndDelivered() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let scheduledDate = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 13, minute: 0)
        ) ?? Date()
        let repeatingID = "ddiary.glucose.before.1300"
        center.pendingRequests[repeatingID] = makeRequest(id: repeatingID)
        center.deliveredIdentifiers = [repeatingID]

        await repository.cancelPlannedGlucoseNotification(
            measurementType: .beforeMeal,
            mealSlot: .breakfast,
            at: scheduledDate
        )

        XCTAssertNil(center.pendingRequests[repeatingID])
        XCTAssertTrue(Set(center.removedPendingIdentifiers.flatMap { $0 }).contains(repeatingID))
        XCTAssertTrue(Set(center.removedDeliveredIdentifiers.flatMap { $0 }).contains(repeatingID))
    }

    func test_cancelPlannedBloodPressureNotification_removesPendingAndDelivered() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let scheduledDate = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()
        let dayID = "ddiary.bp.d20260216.0900"
        center.pendingRequests[dayID] = makeRequest(id: dayID)
        center.deliveredIdentifiers = [dayID]

        await repository.cancelPlannedBloodPressureNotification(at: scheduledDate)

        XCTAssertNil(center.pendingRequests[dayID])
        XCTAssertTrue(Set(center.removedPendingIdentifiers.flatMap { $0 }).contains(dayID))
        XCTAssertTrue(Set(center.removedDeliveredIdentifiers.flatMap { $0 }).contains(dayID))
    }

    func test_cancelPlannedBloodPressureNotification_removesSnoozedCopies() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let scheduledDate = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 9, minute: 0)
        ) ?? Date()
        let pendingSnoozeID = "ddiary.bp.d20260216.0900.snooze.60"
        let deliveredSnoozeID = "ddiary.bp.d20260216.0900.snooze.15"
        let chainedSnoozeID = "ddiary.bp.d20260216.0900.snooze.15.snooze.30"
        let otherSlotSnoozeID = "ddiary.bp.d20260216.2100.snooze.15"
        center.pendingRequests[pendingSnoozeID] = makeRequest(id: pendingSnoozeID)
        center.pendingRequests[chainedSnoozeID] = makeRequest(id: chainedSnoozeID)
        center.pendingRequests[otherSlotSnoozeID] = makeRequest(id: otherSlotSnoozeID)
        center.deliveredIdentifiers = [deliveredSnoozeID, otherSlotSnoozeID]

        await repository.cancelPlannedBloodPressureNotification(at: scheduledDate)

        XCTAssertNil(center.pendingRequests[pendingSnoozeID])
        XCTAssertNil(center.pendingRequests[chainedSnoozeID])
        XCTAssertFalse(center.deliveredIdentifiers.contains(deliveredSnoozeID))
        XCTAssertNotNil(center.pendingRequests[otherSlotSnoozeID], "another slot's snooze must survive")
        XCTAssertTrue(center.deliveredIdentifiers.contains(otherSlotSnoozeID), "another slot's snooze must survive")
    }

    func test_cancelPlannedGlucoseNotification_removesSnoozedCopies() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let scheduledDate = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 13, minute: 0)
        ) ?? Date()
        let pendingSnoozeID = "ddiary.glucose.before.d20260216.1300.snooze.30"
        let deliveredSnoozeID = "ddiary.glucose.before.d20260216.1300.snooze.15"
        let afterMealSnoozeID = "ddiary.glucose.after.d20260216.1300.snooze.15"
        center.pendingRequests[pendingSnoozeID] = makeRequest(id: pendingSnoozeID)
        center.pendingRequests[afterMealSnoozeID] = makeRequest(id: afterMealSnoozeID)
        center.deliveredIdentifiers = [deliveredSnoozeID]

        await repository.cancelPlannedGlucoseNotification(measurementType: .beforeMeal, mealSlot: .lunch, at: scheduledDate)

        XCTAssertNil(center.pendingRequests[pendingSnoozeID])
        XCTAssertFalse(center.deliveredIdentifiers.contains(deliveredSnoozeID))
        XCTAssertNotNil(center.pendingRequests[afterMealSnoozeID], "a different measurement type must survive")
    }

    func test_cancelPlannedGlucoseNotification_afterMeal_removesShiftedOneOffAndItsSnooze() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        // Logged slot time comes from the before-meal timestamp + 2h, so it carries seconds.
        let shiftedDate = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 15, minute: 30, second: 42)
        ) ?? Date()
        let shiftedID = shiftedAfterID(mealSlot: .lunch, day: shiftedDate, calendar: calendar)
        let shiftedSnoozeID = shiftedID + ".snooze.15"
        let otherShiftedID = "ddiary.glucose.after.shifted.dinner.d20260216.2130"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)
        center.pendingRequests[otherShiftedID] = makeRequest(id: otherShiftedID)
        center.deliveredIdentifiers = [shiftedSnoozeID]

        await repository.cancelPlannedGlucoseNotification(measurementType: .afterMeal2h, mealSlot: .lunch, at: shiftedDate)

        XCTAssertNil(center.pendingRequests[shiftedID])
        XCTAssertFalse(center.deliveredIdentifiers.contains(shiftedSnoozeID))
        XCTAssertNotNil(center.pendingRequests[otherShiftedID], "another slot's shifted reminder must survive")
    }

    func test_cancelPlannedGlucoseNotification_afterMeal_keepsAnotherMealsShiftedReminderAtSameTime() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let scheduledDate = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 15, minute: 0)
        ) ?? Date()
        let lunchShiftedID = "ddiary.glucose.after.shifted.lunch.d20260216.1500"
        let breakfastShiftedID = "ddiary.glucose.after.shifted.breakfast.d20260216.1500"
        let breakfastSnoozeID = breakfastShiftedID + ".snooze.15"
        center.pendingRequests[lunchShiftedID] = makeRequest(id: lunchShiftedID)
        center.pendingRequests[breakfastShiftedID] = makeRequest(id: breakfastShiftedID)
        center.deliveredIdentifiers = [breakfastSnoozeID]

        await repository.cancelPlannedGlucoseNotification(measurementType: .afterMeal2h, mealSlot: .lunch, at: scheduledDate)

        XCTAssertNil(center.pendingRequests[lunchShiftedID])
        XCTAssertNotNil(center.pendingRequests[breakfastShiftedID], "breakfast's shifted reminder must survive")
        XCTAssertTrue(center.deliveredIdentifiers.contains(breakfastSnoozeID), "breakfast's snooze must survive")
    }

    func test_rescheduleShiftedAfterMeal2hNotification_keepsAnotherMealsShiftedReminderAtOriginalTime() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let originalAfterDate = calendar.date(byAdding: .hour, value: 2, to: Date()) ?? Date()
        let shiftedAfterDate = originalAfterDate.addingTimeInterval(30 * 60)
        let breakfastShiftedID = shiftedAfterID(mealSlot: .breakfast, day: originalAfterDate, calendar: calendar)
        center.pendingRequests[breakfastShiftedID] = makeRequest(id: breakfastShiftedID)

        await repository.rescheduleShiftedAfterMeal2hNotification(
            mealSlot: .lunch,
            originalAfterDate: originalAfterDate,
            shiftedAfterDate: shiftedAfterDate
        )

        XCTAssertNotNil(center.pendingRequests[breakfastShiftedID], "breakfast's shifted reminder must survive")
        XCTAssertNotNil(center.pendingRequests[shiftedAfterID(mealSlot: .lunch, day: shiftedAfterDate, calendar: calendar)])
    }

    func test_cancelPlannedGlucoseNotification_beforeMeal_keepsShiftedAfterMealOneOff() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let scheduledDate = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: 15, minute: 30)
        ) ?? Date()
        let shiftedID = "ddiary.glucose.after.shifted.lunch.d20260216.1530"
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        await repository.cancelPlannedGlucoseNotification(measurementType: .beforeMeal, mealSlot: .lunch, at: scheduledDate)

        XCTAssertNotNil(center.pendingRequests[shiftedID])
    }

    func test_requestAuthorization_passthroughError() async {
        let center = FakeNotificationCenter()
        center.authorizationResult = .failure(TestError.forced)
        let repository = UserNotificationsRepository(center: center)

        do {
            _ = try await repository.requestAuthorization()
            XCTFail("Expected requestAuthorization to throw")
        } catch {
            // expected
        }
    }

    func test_hasPendingNotificationRequests_returnsFalseForRegularScheduledRequestsOnly() async {
        let center = FakeNotificationCenter()
        center.pendingRequests["ddiary.bp.d20260216.0900"] = makeRequest(id: "ddiary.bp.d20260216.0900")
        center.pendingRequests["ddiary.glucose.before.d20260216.1300"] = makeRequest(id: "ddiary.glucose.before.d20260216.1300")
        center.deliveredIdentifiers = ["ddiary.glucose.before.d20260215.1300"]
        let repository = UserNotificationsRepository(center: center)

        let hasPending = await repository.hasPendingNotificationRequests()

        XCTAssertFalse(hasPending)
    }

    func test_hasPendingNotificationRequests_returnsTrueWhenSnoozedRequestExists() async {
        let center = FakeNotificationCenter()
        center.pendingRequests["ddiary.glucose.before.d20260216.1300.snooze.30"] = makeRequest(
            id: "ddiary.glucose.before.d20260216.1300.snooze.30"
        )
        let repository = UserNotificationsRepository(center: center)

        let hasPending = await repository.hasPendingNotificationRequests()

        XCTAssertTrue(hasPending)
    }

    func test_hasPendingNotificationRequests_returnsTrueWhenShiftedRequestExists() async {
        let center = FakeNotificationCenter()
        center.pendingRequests["ddiary.glucose.after.shifted.lunch.d20260216.1530"] = makeRequest(
            id: "ddiary.glucose.after.shifted.lunch.d20260216.1530"
        )
        let repository = UserNotificationsRepository(center: center)

        let hasPending = await repository.hasPendingNotificationRequests()

        XCTAssertTrue(hasPending)
    }

    func test_hasPendingNotificationRequests_returnsFalseWhenOnlyDeliveredSnoozedRequestExists() async {
        let center = FakeNotificationCenter()
        center.deliveredIdentifiers = ["ddiary.glucose.before.d20260216.1300.snooze.30"]
        let repository = UserNotificationsRepository(center: center)

        let hasPending = await repository.hasPendingNotificationRequests()

        XCTAssertFalse(hasPending)
    }

    func test_rescheduleGlucoseCycle_schedulesOnlyCycleRemindersForWindow() async throws {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)) ?? Date()

        let configuration = GlucoseCycleConfiguration(
            anchorDate: calendar.startOfDay(for: startDate),
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 19, minute: 0),
            bedtime: DateComponents(hour: 22, minute: 15)
        )

        try await repository.rescheduleGlucoseCycle(
            configuration: configuration,
            startDate: startDate,
            numberOfDays: 4,
            dayRolloverMinutes: 0
        )

        let day1 = calendar.startOfDay(for: startDate)
        let day2 = calendar.date(byAdding: .day, value: 1, to: day1) ?? day1
        let day3 = calendar.date(byAdding: .day, value: 2, to: day1) ?? day1
        let day4 = calendar.date(byAdding: .day, value: 3, to: day1) ?? day1

        let expected = Set([
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseBeforePrefix, day: day1, hour: 8, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix, day: day1, hour: 10, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseBeforePrefix, day: day2, hour: 13, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix, day: day2, hour: 15, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseBeforePrefix, day: day3, hour: 19, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix, day: day3, hour: 21, minute: 0, calendar: calendar),
            cycleID(prefix: UserNotificationsRepository.IDs.glucoseBedtimePrefix, day: day4, hour: 22, minute: 15, calendar: calendar),
        ])

        XCTAssertEqual(Set(center.pendingRequests.keys), expected)
    }

    func test_scheduleOneOff_attachesProvidedUserInfo() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let fireDate = Calendar.current.date(
            from: DateComponents(year: 2026, month: 2, day: 17, hour: 15, minute: 30, second: 42)
        ) ?? Date()

        await repository.scheduleOneOff(
            at: fireDate,
            identifier: "ddiary.oneoff.test",
            title: "title",
            body: "body",
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            userInfo: [
                "mealSlot": MealSlot.breakfast.rawValue,
                "measurementType": GlucoseMeasurementType.beforeMeal.rawValue,
            ]
        )

        guard let request = center.pendingRequests["ddiary.oneoff.test"] else {
            XCTFail("Expected one-off request to be scheduled")
            return
        }
        XCTAssertEqual(
            request.content.userInfo["mealSlot"] as? String,
            MealSlot.breakfast.rawValue
        )
        XCTAssertEqual(
            request.content.userInfo["measurementType"] as? String,
            GlucoseMeasurementType.beforeMeal.rawValue
        )
        let trigger = request.trigger as? UNCalendarNotificationTrigger
        XCTAssertEqual(trigger?.dateComponents.second, 42)
    }

    func test_scheduleOneOff_whenPendingCapacityIsFull_evictsFarthestAndSchedulesNewRequest() async {
        let center = FakeNotificationCenter()
        center.maxPendingRequests = 64
        let calendar = Calendar.current
        let baseDate = calendar.date(
            from: DateComponents(year: 2099, month: 2, day: 17, hour: 8, minute: 0)
        ) ?? Date()

        for index in 0..<64 {
            let id = "ddiary.prefill.\(index)"
            let date = calendar.date(byAdding: .minute, value: index, to: baseDate) ?? baseDate
            center.pendingRequests[id] = makeRequest(
                id: id,
                date: date,
                categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
                title: L10n.notificationBPTitle
            )
        }

        let repository = UserNotificationsRepository(center: center)
        let oneOffDate = calendar.date(byAdding: .minute, value: 15, to: baseDate) ?? baseDate
        await repository.scheduleOneOff(
            at: oneOffDate,
            identifier: "ddiary.oneoff.capacity-test",
            title: "title",
            body: "body",
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            userInfo: [:]
        )

        XCTAssertEqual(center.pendingRequests.count, 64)
        XCTAssertNotNil(center.pendingRequests["ddiary.oneoff.capacity-test"])
        let removedPrefillCount = (0..<64).filter { center.pendingRequests["ddiary.prefill.\($0)"] == nil }.count
        XCTAssertEqual(removedPrefillCount, 1)
    }

    func test_snooze_preservesQuickEntryMetadataWhenProvided() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)

        await repository.snooze(
            originalIdentifier: "ddiary.glucose.before.d20990216.1300",
            minutes: 15,
            title: L10n.notificationGlucoseBeforeLunchTitle,
            body: L10n.notificationGlucoseBeforeLunchBody,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            mealSlotRawValue: MealSlot.lunch.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )

        let snoozedID = "ddiary.glucose.before.d20990216.1300.snooze.15"
        let request = try? XCTUnwrap(center.pendingRequests[snoozedID])
        XCTAssertNotNil(request)
        XCTAssertEqual(
            request?.content.userInfo["mealSlot"] as? String,
            MealSlot.lunch.rawValue
        )
        XCTAssertEqual(
            request?.content.userInfo["measurementType"] as? String,
            GlucoseMeasurementType.beforeMeal.rawValue
        )
    }

    func test_snooze_usesInjectedClockForFireDate() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2099, month: 2, day: 16, hour: 13, minute: 5)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow }
        )

        await repository.snooze(
            originalIdentifier: "ddiary.glucose.before.d20990216.1300",
            minutes: 15,
            title: L10n.notificationGlucoseBeforeLunchTitle,
            body: L10n.notificationGlucoseBeforeLunchBody,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            mealSlotRawValue: MealSlot.lunch.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )

        let request = try? XCTUnwrap(center.pendingRequests["ddiary.glucose.before.d20990216.1300.snooze.15"])
        let trigger = request?.trigger as? UNCalendarNotificationTrigger
        XCTAssertEqual(trigger?.dateComponents.year, 2099)
        XCTAssertEqual(trigger?.dateComponents.month, 2)
        XCTAssertEqual(trigger?.dateComponents.day, 16)
        XCTAssertEqual(trigger?.dateComponents.hour, 13)
        XCTAssertEqual(trigger?.dateComponents.minute, 20)
    }

    func test_rescheduleGlucoseCycle_preservesSnoozedNotification() async throws {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let startDate = calendar.date(from: DateComponents(year: 2026, month: 2, day: 16, hour: 7, minute: 30)) ?? Date()

        // Pre-existing snoozed notification that must survive the reschedule.
        let snoozedID = "ddiary.glucose.before.d20260216.1300.snooze.30"
        center.pendingRequests[snoozedID] = makeRequest(id: snoozedID)

        let configuration = GlucoseCycleConfiguration(
            anchorDate: calendar.startOfDay(for: startDate),
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 19, minute: 0),
            bedtime: DateComponents(hour: 22, minute: 15)
        )

        try await repository.rescheduleGlucoseCycle(
            configuration: configuration,
            startDate: startDate,
            numberOfDays: 4,
            dayRolloverMinutes: 0
        )

        XCTAssertNotNil(center.pendingRequests[snoozedID], "snoozed notification must survive rescheduleGlucoseCycle")
    }

    /// Regression: when the user logs a before-meal measurement off-schedule, the after-meal
    /// reminder is shifted (e.g. 20:30 → 21:00). A subsequent `rescheduleGlucoseCycle` call
    /// (triggered by app launch or settings save) must NOT re-add the original cycle time (20:30),
    /// which would result in the user receiving two pushes for the same slot.
    func test_rescheduleGlucoseCycle_doesNotReaddCycleSlotWhenShiftedOneOffIsPending() async throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center, calendar: utc)

        // Dinner day: cycle scheduled 20:30 → user shifted to 21:00.
        // The 20:30 cycle notification was already cancelled by rescheduleShiftedAfterMeal2hNotification,
        // so it is NOT in pendingRequests. Only the shifted 21:00 survives.
        let startDate = utc.date(from: DateComponents(year: 2026, month: 4, day: 14, hour: 19, minute: 5))!
        let shiftedDate = utc.date(from: DateComponents(year: 2026, month: 4, day: 14, hour: 21, minute: 0))!
        let shiftedID = shiftedAfterID(mealSlot: .dinner, day: shiftedDate, calendar: utc)
        center.pendingRequests[shiftedID] = makeRequest(id: shiftedID)

        // The original 20:30 cycle ID — must NOT reappear after reschedule.
        let originalCycleID = cycleID(
            prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix,
            day: utc.date(from: DateComponents(year: 2026, month: 4, day: 14, hour: 20, minute: 30))!,
            hour: 20,
            minute: 30,
            calendar: utc
        )
        XCTAssertNil(center.pendingRequests[originalCycleID], "pre-condition: 20:30 is already cancelled")

        // Anchor = startOfDay for today so today is dinnerDay (step offset 0 % 4 == 2 for dinner).
        // Use a 1-day window so only today's reminders are scheduled.
        let anchorDate = utc.date(from: DateComponents(year: 2026, month: 4, day: 12))! // 2 days before → dinnerDay
        let configuration = GlucoseCycleConfiguration(
            anchorDate: anchorDate,
            breakfast: DateComponents(hour: 8, minute: 0),
            lunch: DateComponents(hour: 13, minute: 0),
            dinner: DateComponents(hour: 18, minute: 30),
            bedtime: DateComponents(hour: 22, minute: 0)
        )

        try await repository.rescheduleGlucoseCycle(
            configuration: configuration,
            startDate: startDate,
            numberOfDays: 1,
            dayRolloverMinutes: 0
        )

        // The shifted 21:00 must still be present.
        XCTAssertNotNil(center.pendingRequests[shiftedID],
                        "shifted 21:00 reminder must survive rescheduleGlucoseCycle")
        // The original 20:30 must NOT be re-added.
        XCTAssertNil(center.pendingRequests[originalCycleID],
                     "20:30 cycle slot must not be re-added when shifted 21:00 is pending for the same slot/day")
    }

    func test_rescheduleBloodPressure_preservesSnoozedNotification() async throws {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)

        // Pre-existing snoozed BP notification.
        let snoozedID = "ddiary.bp.d20260216.0900.snooze.15"
        center.pendingRequests[snoozedID] = makeRequest(id: snoozedID)

        try await repository.rescheduleBloodPressure(times: [540], activeWeekdays: Set(1...7), dayRolloverMinutes: 0)

        XCTAssertNotNil(center.pendingRequests[snoozedID], "snoozed notification must survive rescheduleBloodPressure")
    }

    func test_rescheduleShiftedAfterMeal2hNotification_cancelsOriginalAndSchedulesShiftedOneOff() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let originalAfterDate = calendar.date(
            from: DateComponents(year: 2099, month: 2, day: 16, hour: 15, minute: 0)
        ) ?? Date()
        let shiftedAfterDate = calendar.date(
            from: DateComponents(year: 2099, month: 2, day: 16, hour: 15, minute: 35)
        ) ?? Date()

        let originalCycleID = cycleID(
            prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix,
            day: originalAfterDate,
            hour: 15,
            minute: 0,
            calendar: calendar
        )
        let repeatingID = "ddiary.glucose.after.1500"
        center.pendingRequests[originalCycleID] = makeRequest(id: originalCycleID)
        center.pendingRequests[repeatingID] = makeRequest(id: repeatingID)
        center.deliveredIdentifiers = [originalCycleID, repeatingID]

        await repository.rescheduleShiftedAfterMeal2hNotification(
            mealSlot: .lunch,
            originalAfterDate: originalAfterDate,
            shiftedAfterDate: shiftedAfterDate
        )

        XCTAssertNil(center.pendingRequests[originalCycleID])
        let shiftedID = shiftedAfterID(mealSlot: .lunch, day: shiftedAfterDate, calendar: calendar)
        let shiftedRequest = try? XCTUnwrap(center.pendingRequests[shiftedID])
        XCTAssertNotNil(shiftedRequest)
        XCTAssertEqual(shiftedRequest?.content.categoryIdentifier, UserNotificationsRepository.IDs.glucoseAfterCategory)
        XCTAssertEqual(shiftedRequest?.content.title, L10n.notificationGlucoseAfterLunch2hTitle)
        XCTAssertEqual(
            shiftedRequest?.content.userInfo["mealSlot"] as? String,
            MealSlot.lunch.rawValue
        )
        XCTAssertEqual(
            shiftedRequest?.content.userInfo["measurementType"] as? String,
            GlucoseMeasurementType.afterMeal2h.rawValue
        )
        let removedPending = Set(center.removedPendingIdentifiers.flatMap { $0 })
        XCTAssertTrue(removedPending.contains(originalCycleID))
        XCTAssertTrue(removedPending.contains(repeatingID))
        let removedDelivered = Set(center.removedDeliveredIdentifiers.flatMap { $0 })
        XCTAssertTrue(removedDelivered.contains(originalCycleID))
        XCTAssertTrue(removedDelivered.contains(repeatingID))
    }

    func test_scheduleDebugNotifications_useProductionCategoriesAndPayload() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)

        await repository.scheduleDebugBloodPressureNotification(after: 10)
        await repository.scheduleDebugGlucoseNotification(after: 10)

        let bpRequest = center.pendingRequests.values.first {
            $0.identifier.hasPrefix("ddiary.debug.bp.")
        }
        XCTAssertNotNil(bpRequest)
        XCTAssertEqual(bpRequest?.content.categoryIdentifier, UserNotificationsRepository.IDs.bpCategory)
        XCTAssertEqual(bpRequest?.content.title, L10n.notificationBPTitle)

        let glucoseRequest = center.pendingRequests.values.first {
            $0.identifier.hasPrefix("ddiary.debug.glucose.before.breakfast.")
        }
        XCTAssertNotNil(glucoseRequest)
        XCTAssertEqual(glucoseRequest?.content.categoryIdentifier, UserNotificationsRepository.IDs.glucoseBeforeCategory)
        XCTAssertEqual(glucoseRequest?.content.title, L10n.notificationGlucoseBeforeBreakfastTitle)
        XCTAssertEqual(
            glucoseRequest?.content.userInfo["mealSlot"] as? String,
            MealSlot.breakfast.rawValue
        )
        XCTAssertEqual(
            glucoseRequest?.content.userInfo["measurementType"] as? String,
            GlucoseMeasurementType.beforeMeal.rawValue
        )
    }

    func test_scheduledReminders_returnsPendingAndDeliveredForCurrentDay() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let pendingDate = Date().addingTimeInterval(120)
        let today = pendingDate
        let deliveredDate = pendingDate

        center.pendingRequests["bp.pending"] = makeRequest(
            id: "bp.pending",
            date: pendingDate,
            categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
            title: L10n.notificationBPTitle
        )
        center.deliveredRecordsByID["gl.delivered"] = DeliveredNotificationRecord(
            identifier: "gl.delivered",
            deliveredDate: deliveredDate,
            scheduledDate: deliveredDate,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            title: L10n.notificationGlucoseBeforeLunchTitle,
            mealSlotRawValue: MealSlot.lunch.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )
        center.deliveredIdentifiers.insert("gl.delivered")

        let reminders = await repository.scheduledReminders(on: today)

        XCTAssertEqual(reminders.count, 2)
        XCTAssertTrue(reminders.contains(where: { reminder in
            guard case .bloodPressure = reminder.kind else { return false }
            return calendar.isDate(reminder.date, equalTo: pendingDate, toGranularity: .minute)
        }))
        XCTAssertTrue(reminders.contains(where: { reminder in
            guard case .glucose(let mealSlot, let measurementType) = reminder.kind else { return false }
            return mealSlot == .lunch
                && measurementType == .beforeMeal
                && calendar.isDate(reminder.date, equalTo: deliveredDate, toGranularity: .minute)
        }))
    }

    func test_scheduledReminders_ignoresEntriesOutsideRequestedDay() async {
        let center = FakeNotificationCenter()
        let repository = UserNotificationsRepository(center: center)
        let calendar = Calendar.current
        let today = Date()
        let tomorrow = calendar.date(
            byAdding: .day,
            value: 1,
            to: calendar.startOfDay(for: today)
        ) ?? today.addingTimeInterval(24 * 60 * 60)

        center.pendingRequests["bp.tomorrow"] = makeRequest(
            id: "bp.tomorrow",
            date: tomorrow,
            categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
            title: L10n.notificationBPTitle
        )
        center.deliveredRecordsByID["gl.tomorrow"] = DeliveredNotificationRecord(
            identifier: "gl.tomorrow",
            deliveredDate: tomorrow,
            scheduledDate: tomorrow,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBedtimeCategory,
            title: L10n.notificationGlucoseBedtimeTitle,
            mealSlotRawValue: MealSlot.none.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.bedtime.rawValue
        )
        center.deliveredIdentifiers.insert("gl.tomorrow")

        let reminders = await repository.scheduledReminders(on: today)

        XCTAssertTrue(reminders.isEmpty)
    }

    /// Regression test: iOS can deliver a notification several minutes (or even hours, when
    /// DND/low-power defers it) after the scheduled time. When that delay crosses a minute
    /// boundary the reminder reconstruction and identifier-based cancellation were broken
    /// because scheduledReminders used deliveredDate instead of the original trigger time.
    func test_scheduledReminders_usesScheduledDateNotDeliveredDateForFiltering() async {
        let center = FakeNotificationCenter()
        // Use a fixed Gregorian/UTC calendar and pinned dates so the test is immune to
        // real-clock values, midnight boundaries, DST transitions, and CI timezone differences.
        // Inject the same UTC calendar into the repository so day-range filtering uses UTC
        // boundaries, which are consistent with the pinned UTC dates constructed below.
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        let repository = UserNotificationsRepository(center: center, calendar: utc)
        let todayMid = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12, minute: 0))!
        let tomorrow = utc.date(from: DateComponents(year: 2026, month: 6, day: 16, hour: 0, minute: 30))!
        let referenceDay = utc.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 8, minute: 0))!

        // Record A: scheduled today (noon) but iOS delivered it tomorrow (extreme DND delay).
        // scheduledDate governs filtering → it MUST appear in today's reminders.
        center.deliveredRecordsByID["gl.late"] = DeliveredNotificationRecord(
            identifier: "gl.late",
            deliveredDate: tomorrow,   // delivered next day
            scheduledDate: todayMid,   // planned for today
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            title: L10n.notificationGlucoseBeforeLunchTitle,
            mealSlotRawValue: MealSlot.lunch.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )
        center.deliveredIdentifiers.insert("gl.late")

        // Record B: delivered today but scheduled tomorrow.
        // scheduledDate governs filtering → it must NOT appear in today's reminders.
        center.deliveredRecordsByID["gl.early"] = DeliveredNotificationRecord(
            identifier: "gl.early",
            deliveredDate: todayMid,   // delivered today
            scheduledDate: tomorrow,   // planned for tomorrow
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            title: L10n.notificationGlucoseBeforeBreakfastTitle,
            mealSlotRawValue: MealSlot.breakfast.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )
        center.deliveredIdentifiers.insert("gl.early")

        // Record C: scheduled and delivered today (normal on-time case) — must be INCLUDED.
        center.deliveredRecordsByID["gl.ontime"] = DeliveredNotificationRecord(
            identifier: "gl.ontime",
            deliveredDate: todayMid,
            scheduledDate: todayMid,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            title: L10n.notificationGlucoseBeforeDinnerTitle,
            mealSlotRawValue: MealSlot.dinner.rawValue,
            measurementTypeRawValue: GlucoseMeasurementType.beforeMeal.rawValue
        )
        center.deliveredIdentifiers.insert("gl.ontime")

        let reminders = await repository.scheduledReminders(on: referenceDay)

        // A and C are planned for 2026-06-15; B is planned for 2026-06-16 → 2 results.
        XCTAssertEqual(reminders.count, 2, "scheduledDate, not deliveredDate, governs day-range filtering")
        // A: late-delivered but planned for today — present with the PLANNED (scheduled) time,
        // not deliveredDate (tomorrow). Assert specifically on the lunch slot so Record C
        // (dinner, on-time) cannot mask a regression where Record A wrongly uses deliveredDate.
        XCTAssertTrue(reminders.contains(where: {
            guard case .glucose(let slot, _) = $0.kind else { return false }
            return slot == .lunch && $0.date == todayMid
        }))
        // B: delivered today but planned for tomorrow — absent.
        XCTAssertFalse(reminders.contains(where: {
            guard case .glucose(let slot, _) = $0.kind else { return false }
            return slot == .breakfast
        }))
    }

    // MARK: - cancelAllExceptOneOffRequests

    func test_cancelAllExceptOneOffRequests_removesRegularNotificationsAndPreservesSnoozeAndShifted() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        // IDs are built via the same helpers used by the rest of this test suite so that
        // a format change propagates automatically and the tests don't silently pass with
        // stale strings. Detection relies on `.snooze.` / `.shifted.` substrings, which
        // both helpers embed by construction.
        let bpDay = calendar.date(from: DateComponents(year: 2099, month: 6, day: 1)) ?? Date()
        let glucoseDay = bpDay

        let bpID = cycleID(
            prefix: UserNotificationsRepository.IDs.bpPrefix,
            day: bpDay, hour: 9, minute: 0, calendar: calendar
        )
        let glucoseID = cycleID(
            prefix: UserNotificationsRepository.IDs.glucoseBeforePrefix,
            day: glucoseDay, hour: 8, minute: 0, calendar: calendar
        )
        let snoozeID = bpID + ".snooze.15"
        let shiftedDate = calendar.date(
            from: DateComponents(year: 2099, month: 6, day: 1, hour: 10, minute: 30)
        ) ?? Date()
        let shiftedID = shiftedAfterID(mealSlot: .breakfast, day: shiftedDate, calendar: calendar)

        let futureDate = calendar.date(
            from: DateComponents(year: 2099, month: 6, day: 1, hour: 9, minute: 0)
        ) ?? Date()
        for id in [bpID, glucoseID, snoozeID, shiftedID] {
            center.pendingRequests[id] = makeRequest(
                id: id,
                date: futureDate,
                categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
                title: L10n.notificationBPTitle
            )
        }
        center.deliveredIdentifiers = ["ddiary.bp.delivered"]

        let repository = UserNotificationsRepository(center: center)
        await repository.cancelAllExceptOneOffRequests()

        XCTAssertNil(center.pendingRequests[bpID], "Regular BP notification should be removed")
        XCTAssertNil(center.pendingRequests[glucoseID], "Regular glucose notification should be removed")
        XCTAssertNotNil(center.pendingRequests[snoozeID], "Snoozed notification must be preserved")
        XCTAssertNotNil(center.pendingRequests[shiftedID], "Shifted notification must be preserved")
        XCTAssertEqual(center.deliveredIdentifiers, ["ddiary.bp.delivered"], "Delivered notifications must be left untouched")
    }

    func test_cancelAllExceptOneOffRequests_withNoSnoozedOrShifted_clearsAllPendingAndKeepsDelivered() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let bpDay = calendar.date(from: DateComponents(year: 2099, month: 6, day: 1)) ?? Date()
        let bpID = cycleID(
            prefix: UserNotificationsRepository.IDs.bpPrefix,
            day: bpDay, hour: 9, minute: 0, calendar: calendar
        )
        let futureDate = calendar.date(
            from: DateComponents(year: 2099, month: 6, day: 1, hour: 9, minute: 0)
        ) ?? Date()
        center.pendingRequests[bpID] = makeRequest(
            id: bpID,
            date: futureDate,
            categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
            title: L10n.notificationBPTitle
        )
        center.deliveredIdentifiers = ["ddiary.bp.delivered"]

        let repository = UserNotificationsRepository(center: center)
        await repository.cancelAllExceptOneOffRequests()

        XCTAssertTrue(center.pendingRequests.isEmpty)
        XCTAssertEqual(center.deliveredIdentifiers, ["ddiary.bp.delivered"])
    }

    func test_rescheduleBloodPressure_leavesDeliveredUntouched() async throws {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = date(2026, 2, 16, 12, 0, calendar: calendar)
        let yesterdayID = addDeliveredBP(at: date(2026, 2, 15, 9, 0, calendar: calendar), to: center, calendar: calendar)
        let todayID = addDeliveredBP(at: date(2026, 2, 16, 9, 0, calendar: calendar), to: center, calendar: calendar)
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 1
        )

        try await repository.rescheduleBloodPressure(times: [540], activeWeekdays: Set(1...7), dayRolloverMinutes: 0)

        XCTAssertEqual(center.deliveredIdentifiers, [todayID, yesterdayID])
    }

    func test_cancelBloodPressure_removesTodaysDeliveredToo() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let referenceNow = date(2026, 2, 16, 12, 0, calendar: calendar)
        _ = addDeliveredBP(at: date(2026, 2, 16, 9, 0, calendar: calendar), to: center, calendar: calendar)
        let repository = UserNotificationsRepository(center: center, calendar: calendar, now: { referenceNow })

        await repository.cancelBloodPressure()

        XCTAssertTrue(center.deliveredIdentifiers.isEmpty)
    }

    // MARK: - removeDeliveredNotifications(notMatching:)

    func test_removeDeliveredNotifications_keepsOpenSlotAndItsSnoozeAndRemovesPastDay() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let today = date(2026, 2, 16, 9, 0, calendar: calendar)
        let yesterdayID = addDeliveredBP(at: date(2026, 2, 15, 9, 0, calendar: calendar), to: center, calendar: calendar)
        let todayID = addDeliveredBP(at: today, to: center, calendar: calendar)
        let todaySnoozeID = todayID + ".snooze.15"
        center.deliveredRecordsByID[todaySnoozeID] = makeDeliveredRecord(id: todaySnoozeID, scheduledDate: today.addingTimeInterval(15 * 60))
        center.deliveredIdentifiers.insert(todaySnoozeID)
        center.deliveredIdentifiers.insert("ddiary.debug.bp.1")
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(notMatching: [ScheduledReminder(kind: .bloodPressure, date: today)])

        XCTAssertFalse(center.deliveredIdentifiers.contains(yesterdayID))
        XCTAssertEqual(center.deliveredIdentifiers, [todayID, todaySnoozeID, "ddiary.debug.bp.1"])
    }

    func test_removeDeliveredNotifications_removesSlotWhoseTimeOrWeekdayWasChanged() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        // 09:00 was delivered, then the time was moved to 10:00 (or today's weekday was deselected).
        let oldID = addDeliveredBP(at: date(2026, 2, 16, 9, 0, calendar: calendar), to: center, calendar: calendar)
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(
            notMatching: [ScheduledReminder(kind: .bloodPressure, date: date(2026, 2, 16, 10, 0, calendar: calendar))]
        )
        XCTAssertFalse(center.deliveredIdentifiers.contains(oldID))

        let reAddedID = addDeliveredBP(at: date(2026, 2, 16, 9, 0, calendar: calendar), to: center, calendar: calendar)
        await repository.removeDeliveredNotifications(notMatching: [])
        XCTAssertFalse(center.deliveredIdentifiers.contains(reAddedID))
    }

    func test_removeDeliveredNotifications_afterMealOfPreviousLogicalDay_isRemovedAfterRollover() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        // Rollover 04:00, dinner 03:00: Feb 15's dinner +2h fires at Feb 16 05:00. At 06:00 Today
        // shows Feb 16, whose dinner +2h is Feb 17 05:00.
        let previousAfter = date(2026, 2, 16, 5, 0, calendar: calendar)
        let previousAfterID = cycleID(
            prefix: UserNotificationsRepository.IDs.glucoseAfterPrefix,
            day: previousAfter, hour: 5, minute: 0, calendar: calendar
        )
        center.deliveredRecordsByID[previousAfterID] = makeDeliveredRecord(id: previousAfterID, scheduledDate: previousAfter)
        center.deliveredIdentifiers = [previousAfterID]
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(notMatching: [
            ScheduledReminder(
                kind: .glucose(mealSlot: .dinner, measurementType: .afterMeal2h),
                date: date(2026, 2, 17, 5, 0, calendar: calendar)
            ),
        ])

        XCTAssertTrue(center.deliveredIdentifiers.isEmpty)
    }

    func test_removeDeliveredNotifications_legacyRepeatingReminder_keptOnlyForSlotDay() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let repeatingID = "\(UserNotificationsRepository.IDs.glucoseBeforePrefix)1300"
        let yesterdayRepeatingID = repeatingID + ".snooze.15"
        center.deliveredRecordsByID[repeatingID] = DeliveredNotificationRecord(
            identifier: repeatingID,
            deliveredDate: date(2026, 2, 16, 13, 1, calendar: calendar),
            scheduledDate: nil,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            title: "",
            mealSlotRawValue: nil,
            measurementTypeRawValue: nil
        )
        center.deliveredRecordsByID[yesterdayRepeatingID] = makeDeliveredRecord(
            id: yesterdayRepeatingID,
            scheduledDate: date(2026, 2, 15, 13, 15, calendar: calendar)
        )
        center.deliveredIdentifiers = [repeatingID, yesterdayRepeatingID]
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(notMatching: [
            ScheduledReminder(
                kind: .glucose(mealSlot: .lunch, measurementType: .beforeMeal),
                date: date(2026, 2, 16, 13, 0, calendar: calendar)
            ),
        ])

        XCTAssertEqual(center.deliveredIdentifiers, [repeatingID], "Yesterday's copy of the repeating reminder must go")
    }

    func test_removeDeliveredNotifications_legacyRepeatingSnoozedPastMidnight_isKeptForOpenSlot() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        // Rollover 04:00: Feb 15's 23:50 bedtime slot is still open at 00:30; its legacy repeating
        // reminder was snoozed to 00:05 and then again to 00:20.
        let repeatingID = "\(UserNotificationsRepository.IDs.glucoseBedtimePrefix)2350"
        let snoozeID = repeatingID + ".snooze.15"
        let chainedSnoozeID = snoozeID + ".snooze.15"
        center.deliveredRecordsByID[snoozeID] = makeDeliveredRecord(id: snoozeID, scheduledDate: date(2026, 2, 16, 0, 5, calendar: calendar))
        center.deliveredRecordsByID[chainedSnoozeID] = makeDeliveredRecord(
            id: chainedSnoozeID,
            scheduledDate: date(2026, 2, 16, 0, 20, calendar: calendar)
        )
        center.deliveredIdentifiers = [snoozeID, chainedSnoozeID]
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(notMatching: [
            ScheduledReminder(
                kind: .glucose(mealSlot: .none, measurementType: .bedtime),
                date: date(2026, 2, 15, 23, 50, calendar: calendar)
            ),
        ])

        XCTAssertEqual(center.deliveredIdentifiers, [snoozeID, chainedSnoozeID])
    }

    func test_removeDeliveredNotifications_shiftedAfterMealOfPreviousLogicalDay_isRemovedAfterRollover() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        // Rollover 04:00: yesterday's before-dinner logged at 03:00 shifted its after-meal reminder
        // to 05:00. At 06:00 Today's own after-dinner slot is at 22:00.
        let staleShiftedID = shiftedAfterID(mealSlot: .dinner, day: date(2026, 2, 16, 5, 0, calendar: calendar), calendar: calendar)
        center.deliveredIdentifiers = [staleShiftedID, staleShiftedID + ".snooze.15"]
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        await repository.removeDeliveredNotifications(notMatching: [
            ScheduledReminder(
                kind: .glucose(mealSlot: .dinner, measurementType: .afterMeal2h),
                date: date(2026, 2, 16, 22, 0, calendar: calendar)
            ),
        ])

        XCTAssertTrue(center.deliveredIdentifiers.isEmpty)
    }

    func test_removeDeliveredNotifications_keepsShiftedAfterMealOfOpenSlotOnly() async {
        let center = FakeNotificationCenter()
        let calendar = Calendar.current
        let shiftedDate = date(2026, 2, 16, 10, 30, calendar: calendar)
        let breakfastShiftedID = shiftedAfterID(mealSlot: .breakfast, day: shiftedDate, calendar: calendar)
        let lunchShiftedID = shiftedAfterID(mealSlot: .lunch, day: shiftedDate, calendar: calendar)
        center.deliveredIdentifiers = [breakfastShiftedID, lunchShiftedID]
        let repository = UserNotificationsRepository(center: center, calendar: calendar)

        // The overview keeps the seconds of the before-meal entry the slot was moved after.
        await repository.removeDeliveredNotifications(notMatching: [
            ScheduledReminder(
                kind: .glucose(mealSlot: .breakfast, measurementType: .afterMeal2h),
                date: shiftedDate.addingTimeInterval(50)
            ),
        ])

        XCTAssertEqual(center.deliveredIdentifiers, [breakfastShiftedID])
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, calendar: Calendar) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)) ?? Date()
    }

    /// Adds a delivered BP reminder planned at `scheduledDate` and returns its identifier.
    private func addDeliveredBP(at scheduledDate: Date, to center: FakeNotificationCenter, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: scheduledDate)
        let id = cycleID(
            prefix: UserNotificationsRepository.IDs.bpPrefix,
            day: scheduledDate,
            hour: parts.hour ?? 0,
            minute: parts.minute ?? 0,
            calendar: calendar
        )
        center.deliveredRecordsByID[id] = makeDeliveredRecord(id: id, scheduledDate: scheduledDate)
        center.deliveredIdentifiers.insert(id)
        return id
    }

    private func makeDeliveredRecord(id: String, scheduledDate: Date) -> DeliveredNotificationRecord {
        DeliveredNotificationRecord(
            identifier: id,
            deliveredDate: scheduledDate,
            scheduledDate: scheduledDate,
            categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
            title: L10n.notificationBPTitle,
            mealSlotRawValue: nil,
            measurementTypeRawValue: nil
        )
    }

    private static let glucosePrefixes = [
        UserNotificationsRepository.IDs.glucoseBeforePrefix,
        UserNotificationsRepository.IDs.glucoseAfterPrefix,
        UserNotificationsRepository.IDs.glucoseBedtimePrefix,
    ]

    /// Repository over a center that refuses requests past the system limit of 64, with a fixed clock
    /// on Monday 2026-02-16 at the given time and the production 28-day horizon.
    private func makeSharedLimitRepository(
        hour: Int,
        minute: Int
    ) -> (center: FakeNotificationCenter, repository: UserNotificationsRepository, now: Date) {
        let center = FakeNotificationCenter()
        center.maxPendingRequests = 64
        let calendar = Calendar.current
        let referenceNow = calendar.date(
            from: DateComponents(year: 2026, month: 2, day: 16, hour: hour, minute: minute)
        ) ?? Date()
        let repository = UserNotificationsRepository(
            center: center,
            calendar: calendar,
            now: { referenceNow },
            schedulingWindowDays: 28
        )
        return (center, repository, referenceNow)
    }

    /// Same setup as `makeSharedLimitRepository`, `minute` minutes into Tuesday 2026-02-17.
    private func makeRepositoryPastMidnight(
        center: FakeNotificationCenter,
        minute: Int = 10
    ) -> UserNotificationsRepository {
        let referenceNow = date(2026, 2, 17, 0, minute, calendar: .current)
        return UserNotificationsRepository(center: center, now: { referenceNow }, schedulingWindowDays: 28)
    }

    /// Sorted, distinct day offsets (0 = the day of `reference`) of the pending requests with these prefixes.
    private func scheduledDayOffsets(
        _ center: FakeNotificationCenter,
        prefixes: [String],
        from reference: Date
    ) -> [Int] {
        let calendar = Calendar.current
        let startOfReference = calendar.startOfDay(for: reference)
        let offsets = center.pendingRequests.values
            .filter { request in prefixes.contains { request.identifier.hasPrefix($0) } }
            .compactMap { request -> Int? in
                guard
                    let trigger = request.trigger as? UNCalendarNotificationTrigger,
                    let fireDate = calendar.date(from: trigger.dateComponents)
                else { return nil }
                return calendar.dateComponents(
                    [.day],
                    from: startOfReference,
                    to: calendar.startOfDay(for: fireDate)
                ).day
            }
        return Array(Set(offsets)).sorted()
    }

    private func makeRequest(id: String) -> UNNotificationRequest {
        UNNotificationRequest(
            identifier: id,
            content: UNMutableNotificationContent(),
            trigger: nil
        )
    }

    private func makeRequest(
        id: String,
        date: Date,
        categoryIdentifier: String,
        title: String,
        mealSlot: MealSlot? = nil,
        measurementType: GlucoseMeasurementType? = nil
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.categoryIdentifier = categoryIdentifier
        content.title = title
        var userInfo: [AnyHashable: Any] = [:]
        if let mealSlot {
            userInfo["mealSlot"] = mealSlot.rawValue
        }
        if let measurementType {
            userInfo["measurementType"] = measurementType.rawValue
        }
        if !userInfo.isEmpty {
            content.userInfo = userInfo
        }
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }

    private func cycleID(prefix: String, day: Date, hour: Int, minute: Int, calendar: Calendar) -> String {
        var dayParts = calendar.dateComponents([.year, .month, .day], from: day)
        dayParts.hour = hour
        dayParts.minute = minute
        let y = dayParts.year ?? 0
        let mo = dayParts.month ?? 0
        let d = dayParts.day ?? 0
        return "\(prefix)d\(String(format: "%04d", y))\(String(format: "%02d", mo))\(String(format: "%02d", d)).\(String(format: "%02d", hour))\(String(format: "%02d", minute))"
    }

    private func shiftedAfterID(mealSlot: MealSlot, day: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: day)
        let y = parts.year ?? 0
        let mo = parts.month ?? 0
        let d = parts.day ?? 0
        let h = parts.hour ?? 0
        let m = parts.minute ?? 0
        return "\(UserNotificationsRepository.IDs.glucoseAfterPrefix)shifted.\(mealSlot.rawValue).d\(String(format: "%04d", y))\(String(format: "%02d", mo))\(String(format: "%02d", d)).\(String(format: "%02d", h))\(String(format: "%02d", m))"
    }
}

final class FakeNotificationCenter: UserNotificationCentering, @unchecked Sendable {
    /// Stable sentinel date used when auto-populating delivered records from `deliveredIdentifiers`.
    /// Fixed to 2001-01-01 00:00:00 UTC so tests that rely on this path are not time-dependent.
    static let defaultDeliveredDate = Date(timeIntervalSinceReferenceDate: 0)

    var authorizationResult: Result<Bool, Error> = .success(true)
    var categories: [UNNotificationCategory] = []
    var pendingRequests: [String: UNNotificationRequest] = [:]
    var maxPendingRequests: Int?
    var forcedAddFailures = 0
    var deliveredIdentifiers: Set<String> = [] {
        didSet {
            deliveredRecordsByID = deliveredRecordsByID.filter { deliveredIdentifiers.contains($0.key) }
            for identifier in deliveredIdentifiers where deliveredRecordsByID[identifier] == nil {
                deliveredRecordsByID[identifier] = DeliveredNotificationRecord(
                    identifier: identifier,
                    deliveredDate: FakeNotificationCenter.defaultDeliveredDate,
                    scheduledDate: nil,
                    categoryIdentifier: "",
                    title: "",
                    mealSlotRawValue: nil,
                    measurementTypeRawValue: nil
                )
            }
        }
    }
    var deliveredRecordsByID: [String: DeliveredNotificationRecord] = [:]
    var removedPendingIdentifiers: [[String]] = []
    var removedDeliveredIdentifiers: [[String]] = []

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        switch authorizationResult {
        case .success(let granted):
            return granted
        case .failure(let error):
            throw error
        }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        self.categories = Array(categories)
    }

    func addOrReplace(request: UNNotificationRequest) async -> Bool {
        if forcedAddFailures > 0 {
            forcedAddFailures -= 1
            return false
        }
        if let maxPendingRequests, pendingRequests[request.identifier] == nil, pendingRequests.count >= maxPendingRequests {
            return false
        }
        pendingRequests[request.identifier] = request
        return true
    }

    func removePendingNotificationRequests(withIdentifiers ids: [String]) {
        removedPendingIdentifiers.append(ids)
        for id in ids {
            pendingRequests.removeValue(forKey: id)
        }
    }

    func removeDeliveredNotifications(withIdentifiers ids: [String]) {
        removedDeliveredIdentifiers.append(ids)
        for id in ids {
            deliveredIdentifiers.remove(id)
            deliveredRecordsByID.removeValue(forKey: id)
        }
    }

    func removeAllPendingNotificationRequests() {
        pendingRequests.removeAll()
    }

    func removeAllDeliveredNotifications() {
        deliveredIdentifiers.removeAll()
        deliveredRecordsByID.removeAll()
    }

    func pendingRequestIdentifiers() async -> [String] {
        pendingRequests.keys.sorted()
    }

    func deliveredNotificationIdentifiers() async -> [String] {
        deliveredIdentifiers.sorted()
    }

    func pendingNotificationRecords() async -> [PendingNotificationRecord] {
        pendingRequests.values.map { request in
            let nextTriggerDate = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
            return PendingNotificationRecord(
                identifier: request.identifier,
                nextTriggerDate: nextTriggerDate,
                categoryIdentifier: request.content.categoryIdentifier,
                title: request.content.title,
                mealSlotRawValue: request.content.userInfo["mealSlot"] as? String,
                measurementTypeRawValue: request.content.userInfo["measurementType"] as? String
            )
        }
    }

    func deliveredNotificationRecords() async -> [DeliveredNotificationRecord] {
        Array(deliveredRecordsByID.values)
    }

    var badgeCount: Int = 0

    func setBadgeCount(_ count: Int) async {
        badgeCount = count
    }
}
