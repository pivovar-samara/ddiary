import Foundation
import UserNotifications

struct PendingNotificationRecord: Sendable {
    let identifier: String
    let nextTriggerDate: Date?
    let categoryIdentifier: String
    let title: String
    let mealSlotRawValue: String?
    let measurementTypeRawValue: String?
}

struct DeliveredNotificationRecord: Sendable {
    let identifier: String
    let deliveredDate: Date
    /// Original planned fire date reconstructed from the trigger's dateComponents.
    /// Use this (rather than deliveredDate) when you need the scheduled time — iOS can
    /// deliver a notification minutes after its scheduled time (DND, low-power, throttling),
    /// so deliveredDate may differ from the planned minute, breaking identifier-based lookup.
    let scheduledDate: Date?
    let categoryIdentifier: String
    let title: String
    let mealSlotRawValue: String?
    let measurementTypeRawValue: String?
}

protocol UserNotificationCentering: Sendable {
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func setNotificationCategories(_ categories: Set<UNNotificationCategory>)
    func addOrReplace(request: UNNotificationRequest) async -> Bool
    func removePendingNotificationRequests(withIdentifiers ids: [String])
    func removeDeliveredNotifications(withIdentifiers ids: [String])
    func removeAllPendingNotificationRequests()
    func removeAllDeliveredNotifications()
    func pendingRequestIdentifiers() async -> [String]
    func deliveredNotificationIdentifiers() async -> [String]
    func pendingNotificationRecords() async -> [PendingNotificationRecord]
    func deliveredNotificationRecords() async -> [DeliveredNotificationRecord]
    func setBadgeCount(_ count: Int) async
}

struct LiveUserNotificationCenter: UserNotificationCentering, @unchecked Sendable {
    private let center: UNUserNotificationCenter

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            center.requestAuthorization(options: options) { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func setNotificationCategories(_ categories: Set<UNNotificationCategory>) {
        center.setNotificationCategories(categories)
    }

    func addOrReplace(request: UNNotificationRequest) async -> Bool {
        center.removePendingNotificationRequests(withIdentifiers: [request.identifier])
        return await withCheckedContinuation { continuation in
            center.add(request) { error in
                continuation.resume(returning: error == nil)
            }
        }
    }

    func removePendingNotificationRequests(withIdentifiers ids: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: ids)
    }

    func removeDeliveredNotifications(withIdentifiers ids: [String]) {
        center.removeDeliveredNotifications(withIdentifiers: ids)
    }

    func removeAllPendingNotificationRequests() {
        center.removeAllPendingNotificationRequests()
    }

    func removeAllDeliveredNotifications() {
        center.removeAllDeliveredNotifications()
    }

    func pendingRequestIdentifiers() async -> [String] {
        await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                continuation.resume(returning: requests.map(\.identifier))
            }
        }
    }

    func deliveredNotificationIdentifiers() async -> [String] {
        await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                continuation.resume(returning: notifications.map { $0.request.identifier })
            }
        }
    }

    func pendingNotificationRecords() async -> [PendingNotificationRecord] {
        await withCheckedContinuation { continuation in
            center.getPendingNotificationRequests { requests in
                let records = requests.map { request in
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
                continuation.resume(returning: records)
            }
        }
    }

    func deliveredNotificationRecords() async -> [DeliveredNotificationRecord] {
        await withCheckedContinuation { continuation in
            center.getDeliveredNotifications { notifications in
                // Build the calendar once outside the loop (not inside map).
                let baseCalendar = Calendar.current
                let records = notifications.map { notification in
                    let calendarTrigger = notification.request.trigger as? UNCalendarNotificationTrigger
                    let scheduledDate: Date? = calendarTrigger.flatMap { trigger in
                        // Only reconstruct when the components are complete enough to produce a
                        // meaningful date. Repeating (non-cycle) triggers store only hour/minute;
                        // Calendar.date(from:) on such incomplete components fills in arbitrary
                        // defaults instead of returning nil, silently yielding the wrong date.
                        let dc = trigger.dateComponents
                        guard dc.year != nil, dc.month != nil, dc.day != nil,
                              dc.hour != nil, dc.minute != nil
                        else { return nil }
                        // Prefer the calendar encoded in the components (e.g. non-Gregorian),
                        // falling back to baseCalendar if absent. Then honour the timezone so
                        // that hours round-trip correctly around DST transitions.
                        var cal = dc.calendar ?? baseCalendar
                        if let tz = dc.timeZone { cal.timeZone = tz }
                        return cal.date(from: dc)
                    }
                    return DeliveredNotificationRecord(
                        identifier: notification.request.identifier,
                        deliveredDate: notification.date,
                        scheduledDate: scheduledDate,
                        categoryIdentifier: notification.request.content.categoryIdentifier,
                        title: notification.request.content.title,
                        mealSlotRawValue: notification.request.content.userInfo["mealSlot"] as? String,
                        measurementTypeRawValue: notification.request.content.userInfo["measurementType"] as? String
                    )
                }
                continuation.resume(returning: records)
            }
        }
    }

    func setBadgeCount(_ count: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            center.setBadgeCount(count) { _ in continuation.resume() }
        }
    }
}

/*
Usage notes:

- Call `UserNotificationsRepository.registerCategories()` once at app launch to register notification categories.

- Call `NotificationsRepository.scheduleAllNotifications(settings:)` whenever notification settings change to schedule or reschedule notifications.

- Handle incoming notification responses in your App or Scene delegate's UNUserNotificationCenterDelegate method, e.g.:

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if let action = UserNotificationsRepository.parseAction(from: response) {
            switch action {
            case .enter: /* handle enter action */
            case .skip: /* handle skip action */
            case .snooze(let minutes): /* handle snooze for given minutes */
            }
        }
        completionHandler()
    }

*/

struct UserNotificationsRepository: NotificationsRepository, Sendable {
    private static let maxPendingNotificationRequests = 64
    /// Farthest a planned after-meal reminder can be from the shifted one-off that replaces it. Keeps
    /// a one-off from taking a slot days away, as cycle mode has one meal's slot only every few days.
    private static let maxShiftedReminderDistance: TimeInterval = 12 * 60 * 60
    private let center: any UserNotificationCentering
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let schedulingWindowDays: Int

    init(
        center: any UserNotificationCentering = LiveUserNotificationCenter(),
        calendar: Calendar = .current,
        now: @escaping @Sendable () -> Date = Date.init,
        schedulingWindowDays: Int = 28
    ) {
        self.center = center
        self.calendar = calendar
        self.now = now
        self.schedulingWindowDays = max(1, schedulingWindowDays)
    }

    // MARK: - Identifiers
    enum IDs {
        // Categories
        static let bpCategory = "ddiary.bp.category"
        static let glucoseBeforeCategory = "ddiary.glucose.before.category"
        static let glucoseAfterCategory = "ddiary.glucose.after.category"
        static let glucoseBedtimeCategory = "ddiary.glucose.bedtime.category"

        // Actions
        static let enterAction = "ddiary.action.enter"
        static let skipAction = "ddiary.action.skip"
        static let snooze15Action = "ddiary.action.snooze.15"
        static let snooze30Action = "ddiary.action.snooze.30"
        static let snooze60Action = "ddiary.action.snooze.60"
        // Prefixes
        static let bpPrefix = "ddiary.bp."
        static let glucoseBeforePrefix = "ddiary.glucose.before."
        static let glucoseAfterPrefix = "ddiary.glucose.after."
        static let glucoseBedtimePrefix = "ddiary.glucose.bedtime."
    }

    // MARK: - Public category registration
    static func registerCategories(center: any UserNotificationCentering = LiveUserNotificationCenter()) {
        let enter = UNNotificationAction(identifier: IDs.enterAction, title: L10n.notificationActionEnter, options: [.foreground])
        let skip = UNNotificationAction(identifier: IDs.skipAction, title: L10n.notificationActionSkip, options: [])
        let snooze15 = UNNotificationAction(identifier: IDs.snooze15Action, title: L10n.notificationActionSnooze(15), options: [])
        let snooze30 = UNNotificationAction(identifier: IDs.snooze30Action, title: L10n.notificationActionSnooze(30), options: [])
        let snooze60 = UNNotificationAction(identifier: IDs.snooze60Action, title: L10n.notificationActionSnooze(60), options: [])

        let bpCategory = UNNotificationCategory(
            identifier: IDs.bpCategory,
            actions: [enter, snooze15, snooze30, snooze60, skip],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let glucoseBeforeCategory = UNNotificationCategory(
            identifier: IDs.glucoseBeforeCategory,
            actions: [enter, snooze15, snooze30, snooze60, skip],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let glucoseAfterCategory = UNNotificationCategory(
            identifier: IDs.glucoseAfterCategory,
            actions: [enter, snooze15, snooze30, snooze60, skip],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        let glucoseBedtimeCategory = UNNotificationCategory(
            identifier: IDs.glucoseBedtimeCategory,
            actions: [enter, snooze15, snooze30, snooze60, skip],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )

        center.setNotificationCategories([bpCategory, glucoseBeforeCategory, glucoseAfterCategory, glucoseBedtimeCategory])
    }

    // MARK: - NotificationsRepository
    func requestAuthorization() async throws -> Bool {
        try await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    func hasPendingNotificationRequests() async -> Bool {
        let pendingIDs = await center.pendingRequestIdentifiers()
        return pendingIDs.contains(where: shouldPreservePendingRequestOnStartup)
    }

    func scheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws {
        let normalizedWeekdays = Set(activeWeekdays.filter { (1...7).contains($0) })
        let normalizedTimes = Array(Set(times))
        guard !normalizedWeekdays.isEmpty, !normalizedTimes.isEmpty else { return }
        let windowDays = await effectiveWindowDays(
            remindersPerDay: normalizedTimes.count,
            requestedWindowDays: nil
        )
        guard windowDays > 0 else { return }

        let baseNow = now()
        let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
        for day in upcomingSchedulingDays(from: baseNow, windowDays: windowDays, boundary: boundary) {
            let weekday = calendar.component(.weekday, from: day)
            guard normalizedWeekdays.contains(weekday) else { continue }
            for minutes in normalizedTimes {
                let hm = minutesToHourMinute(minutes)
                let fireDate = boundary.slotDate(on: day, hour: hm.hour, minute: hm.minute)
                guard let fireDate, fireDate > baseNow else { continue }

                let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let id = cycleIdentifier(prefix: IDs.bpPrefix, at: fireDate, calendar: calendar)
                let content = makeContent(
                    title: L10n.notificationBPTitle,
                    body: L10n.notificationBPBody,
                    categoryIdentifier: IDs.bpCategory
                )
                let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
                _ = await center.addOrReplace(request: request)
            }
        }
    }

    func cancelBloodPressure() async {
        await removeAll(withPrefixes: [IDs.bpPrefix])
    }

    func rescheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws {
        await removeAll(withPrefixes: [IDs.bpPrefix], preservingOneOff: true)
        try await scheduleBloodPressure(
            times: times,
            activeWeekdays: activeWeekdays,
            dayRolloverMinutes: dayRolloverMinutes
        )
    }

    func scheduleGlucoseBeforeMeal(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws {
        try await scheduleGlucoseBeforeMeal(
            breakfast: breakfast,
            lunch: lunch,
            dinner: dinner,
            isEnabled: isEnabled,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: nil
        )
    }

    func scheduleGlucoseAfterMeal2h(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws {
        try await scheduleGlucoseAfterMeal2h(
            breakfast: breakfast,
            lunch: lunch,
            dinner: dinner,
            isEnabled: isEnabled,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: nil
        )
    }

    func scheduleGlucoseBedtime(isEnabled: Bool, time: DateComponents?, dayRolloverMinutes: Int) async throws {
        try await scheduleGlucoseBedtime(
            isEnabled: isEnabled,
            time: time,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: nil
        )
    }

    func cancelGlucose() async {
        await removeAll(withPrefixes: [IDs.glucoseBeforePrefix, IDs.glucoseAfterPrefix, IDs.glucoseBedtimePrefix])
    }

    func rescheduleGlucose(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        enableBeforeMeal: Bool,
        enableAfterMeal2h: Bool,
        bedtimeTime: DateComponents?,
        dayRolloverMinutes: Int
    ) async throws {
        await removeAll(
            withPrefixes: [IDs.glucoseBeforePrefix, IDs.glucoseAfterPrefix, IDs.glucoseBedtimePrefix],
            preservingOneOff: true
        )
        let bedtimeEnabled = bedtimeTime != nil
        let remindersPerDay =
            (enableBeforeMeal ? 3 : 0)
            + (enableAfterMeal2h ? 3 : 0)
            + (bedtimeEnabled ? 1 : 0)
        let windowDays = await effectiveWindowDays(
            remindersPerDay: remindersPerDay,
            requestedWindowDays: nil
        )
        guard windowDays > 0 else { return }
        try await scheduleGlucoseBeforeMeal(
            breakfast: breakfast,
            lunch: lunch,
            dinner: dinner,
            isEnabled: enableBeforeMeal,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: windowDays
        )
        try await scheduleGlucoseAfterMeal2h(
            breakfast: breakfast,
            lunch: lunch,
            dinner: dinner,
            isEnabled: enableAfterMeal2h,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: windowDays
        )
        try await scheduleGlucoseBedtime(
            isEnabled: bedtimeEnabled,
            time: bedtimeTime,
            dayRolloverMinutes: dayRolloverMinutes,
            windowDaysOverride: windowDays
        )
    }

    func rescheduleGlucoseCycle(
        configuration: GlucoseCycleConfiguration,
        startDate: Date,
        numberOfDays: Int,
        dayRolloverMinutes: Int
    ) async throws {
        await removeAll(
            withPrefixes: [IDs.glucoseBeforePrefix, IDs.glucoseAfterPrefix, IDs.glucoseBedtimePrefix],
            preservingOneOff: true
        )
        try await scheduleGlucoseCycle(
            configuration: configuration,
            startDate: startDate,
            numberOfDays: numberOfDays,
            dayRolloverMinutes: dayRolloverMinutes
        )
    }

    /// Plans BP and glucose together against the one system limit of pending requests.
    ///
    /// Every reminder inside the horizon (at most `schedulingWindowDays` days) is a candidate; the
    /// candidates are ordered by fire time and the nearest ones that fit the remaining capacity are
    /// scheduled. So both kinds reach about the same day, and when only one kind is enabled (or BP is
    /// active on a few weekdays) the unused places go to the other kind or to later days.
    func rescheduleReminders(
        bloodPressure: BloodPressureSchedule?,
        glucose: GlucoseSchedule?,
        skipping completedSlots: [ScheduledReminder]
    ) async throws {
        await removeAll(
            withPrefixes: [IDs.bpPrefix, IDs.glucoseBeforePrefix, IDs.glucoseAfterPrefix, IDs.glucoseBedtimePrefix],
            preservingOneOff: true
        )
        // Taken after the removal: what is still pending (snoozed, shifted, foreign) keeps its place.
        let pendingIDs = Set(await center.pendingRequestIdentifiers())
        let capacity = max(0, Self.maxPendingNotificationRequests - pendingIDs.count)
        guard capacity > 0 else { return }

        let baseNow = now()
        var candidates: [ReminderCandidate] = []
        if let bloodPressure {
            candidates += bloodPressureCandidates(schedule: bloodPressure, after: baseNow)
        }
        if let glucose {
            candidates += glucoseCandidates(schedule: glucose, after: baseNow, pendingIDs: pendingIDs)
        }

        let completedIDs = Set(completedSlots.map(plannedIdentifier(for:)))
        var seenIDs: Set<String> = []
        let selected = candidates
            .filter { !completedIDs.contains($0.request.identifier) }
            .sorted { lhs, rhs in
                lhs.fireDate == rhs.fireDate
                    ? lhs.request.identifier < rhs.request.identifier
                    : lhs.fireDate < rhs.fireDate
            }
            // Two reminders with one identifier collapse into one request, so count them once.
            .filter { seenIDs.insert($0.request.identifier).inserted }
            .prefix(capacity)

        for candidate in selected {
            _ = await center.addOrReplace(request: candidate.request)
        }
    }

    func cancelAll() async {
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
    }

    func setBadgeCount(_ count: Int) async {
        await center.setBadgeCount(count)
    }

    func cancelAllExceptOneOffRequests() async {
        let allPendingIDs = await center.pendingRequestIdentifiers()
        let toRemove = allPendingIDs.filter { !shouldPreservePendingRequestOnStartup($0) }
        center.removePendingNotificationRequests(withIdentifiers: toRemove)
    }

    public func removeDeliveredNotifications(notMatching openSlots: [ScheduledReminder]) async {
        let calendar = self.calendar
        // Dated identifiers name one occurrence, so they are matched as is.
        var keptDatedIDs: Set<String> = []
        // Legacy repeating identifiers carry only the time (and weekday), so a delivery is kept only
        // when it happened within a day from a matching open slot's time: the slot's own firing and
        // its snoozes, even past midnight, fall in there, while earlier days' copies do not.
        var keptRepeatingStarts: [String: [Date]] = [:]
        for slot in openSlots {
            let components = calendar.dateComponents([.hour, .minute], from: slot.date)
            let prefix: String
            let repeatingID: String
            switch slot.kind {
            case .bloodPressure:
                prefix = IDs.bpPrefix
                let weekday = calendar.component(.weekday, from: slot.date)
                repeatingID = identifier(prefix: prefix, components: components, weekday: weekday)
            case .glucose(let mealSlot, let measurementType):
                prefix = glucosePrefix(for: measurementType)
                repeatingID = identifier(prefix: prefix, components: components)
                if measurementType == .afterMeal2h, mealSlot != .none {
                    keptDatedIDs.insert(
                        "\(IDs.glucoseAfterPrefix)shifted.\(mealSlot.rawValue).\(slotToken(at: slot.date, calendar: calendar))"
                    )
                }
            }
            keptDatedIDs.insert(cycleIdentifier(prefix: prefix, at: slot.date, calendar: calendar))
            let slotMinute = calendar.date(from: calendar.dateComponents([.year, .month, .day, .hour, .minute], from: slot.date)) ?? slot.date
            keptRepeatingStarts[repeatingID, default: []].append(slotMinute)
        }

        let reminderPrefixes = [IDs.bpPrefix, IDs.glucoseBeforePrefix, IDs.glucoseAfterPrefix, IDs.glucoseBedtimePrefix]
        let staleIDs = await center.deliveredNotificationRecords()
            .filter { record in
                guard reminderPrefixes.contains(where: { record.identifier.hasPrefix($0) }) else { return false }
                let root = rootIdentifier(record.identifier)
                if keptDatedIDs.contains(root) { return false }
                let occurrence = record.scheduledDate ?? record.deliveredDate
                let starts = keptRepeatingStarts[root] ?? []
                return !starts.contains { start in
                    occurrence >= start && occurrence < (calendar.date(byAdding: .day, value: 1, to: start) ?? start)
                }
            }
            .map(\.identifier)
        guard !staleIDs.isEmpty else { return }
        center.removeDeliveredNotifications(withIdentifiers: staleIDs)
    }

    // MARK: - One-off helpers (snooze / cancel by id)
    /// Schedule a one-off notification at the specified date with provided content.
    /// This does not repeat and is useful for action-driven follow-up reminders.
    public func scheduleOneOff(
        at date: Date,
        identifier: String,
        title: String,
        body: String,
        categoryIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) async {
        await reservePendingCapacityForOneOff(excluding: identifier)
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        let content = makeContent(
            title: title,
            body: body,
            categoryIdentifier: categoryIdentifier,
            userInfo: userInfo
        )
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        let scheduled = await center.addOrReplace(request: request)
        guard !scheduled else { return }

        // Recover from transient add failures (typically 64-pending cap races) by freeing one slot and retrying once.
        await reservePendingCapacityForOneOff(excluding: identifier)
        _ = await center.addOrReplace(request: request)
    }

    /// Convenience for snoozing: schedules a one-off notification after N minutes.
    /// Does not cancel the original planned reminder; it simply adds a one-time reminder.
    public func snooze(
        originalIdentifier: String,
        minutes: Int,
        title: String,
        body: String,
        categoryIdentifier: String,
        mealSlotRawValue: String?,
        measurementTypeRawValue: String?
    ) async {
        let fireDate = now().addingTimeInterval(TimeInterval(minutes * 60))
        let snoozedID = originalIdentifier + ".snooze.\(minutes)"
        var userInfo: [AnyHashable: Any] = [:]
        if let mealSlotRawValue {
            userInfo["mealSlot"] = mealSlotRawValue
        }
        if let measurementTypeRawValue {
            userInfo["measurementType"] = measurementTypeRawValue
        }
        await scheduleOneOff(
            at: fireDate,
            identifier: snoozedID,
            title: title,
            body: body,
            categoryIdentifier: categoryIdentifier,
            userInfo: userInfo
        )
    }

    /// Cancel a specific notification by identifier (both pending and delivered).
    public func cancel(withIdentifier id: String) async {
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    public func cancelPlannedBloodPressureNotification(at scheduledDate: Date) async {
        let calendar = self.calendar
        let weekday = calendar.component(.weekday, from: scheduledDate)
        let components = calendar.dateComponents([.hour, .minute], from: scheduledDate)
        let repeatingID = identifier(prefix: IDs.bpPrefix, components: components, weekday: weekday)
        let dayID = cycleIdentifier(prefix: IDs.bpPrefix, at: scheduledDate, calendar: calendar)
        await removePlannedSlotNotifications(baseIDs: [repeatingID, dayID])
    }

    public func cancelPlannedGlucoseNotification(
        measurementType: GlucoseMeasurementType,
        mealSlot: MealSlot,
        at scheduledDate: Date
    ) async {
        let calendar = self.calendar
        let prefix = glucosePrefix(for: measurementType)
        let components = calendar.dateComponents([.hour, .minute], from: scheduledDate)
        let repeatingID = identifier(prefix: prefix, components: components)
        let cycleID = cycleIdentifier(prefix: prefix, at: scheduledDate, calendar: calendar)
        var baseIDs: Set<String> = [cycleID, repeatingID]
        // An after-meal slot may have been moved to a shifted one-off for the same meal and time,
        // so it has to go too once the value is logged. Another meal's shifted reminder that
        // happens to share the time must survive.
        if measurementType == .afterMeal2h, mealSlot != .none {
            baseIDs.insert(
                "\(IDs.glucoseAfterPrefix)shifted.\(mealSlot.rawValue).\(slotToken(at: scheduledDate, calendar: calendar))"
            )
        }
        await removePlannedSlotNotifications(baseIDs: baseIDs)
    }

    public func scheduledReminders(on day: Date) async -> [ScheduledReminder] {
        let calendar = self.calendar
        let dayStart = calendar.startOfDay(for: day)
        let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        var reminders: [ScheduledReminder] = []

        let pending = await center.pendingNotificationRecords()
        for record in pending {
            guard let scheduledDate = record.nextTriggerDate else { continue }
            guard scheduledDate >= dayStart, scheduledDate < dayEnd else { continue }
            if let reminder = scheduledReminder(
                categoryIdentifier: record.categoryIdentifier,
                title: record.title,
                mealSlotRawValue: record.mealSlotRawValue,
                measurementTypeRawValue: record.measurementTypeRawValue,
                at: scheduledDate
            ) {
                reminders.append(reminder)
            }
        }

        let delivered = await center.deliveredNotificationRecords()
        for record in delivered {
            // Use scheduledDate (from trigger components) for day-range filtering and for passing
            // back to callers as the "planned time". deliveredDate can differ by several minutes
            // (DND, low-power throttling), which would produce a wrong originalAfterDate when
            // the caller uses it to reconstruct an identifier for cancelPlannedGlucoseNotification.
            let referenceDate = record.scheduledDate ?? record.deliveredDate
            guard referenceDate >= dayStart, referenceDate < dayEnd else { continue }
            if let reminder = scheduledReminder(
                categoryIdentifier: record.categoryIdentifier,
                title: record.title,
                mealSlotRawValue: record.mealSlotRawValue,
                measurementTypeRawValue: record.measurementTypeRawValue,
                at: referenceDate
            ) {
                reminders.append(reminder)
            }
        }

        return deduplicate(reminders: reminders, calendar: calendar)
            .sorted { $0.date < $1.date }
    }

    // MARK: - Handling helpers for App/Scene delegate

    /// Parses the action from a UNNotificationResponse.
    /// Use this inside your UNUserNotificationCenterDelegate's didReceive response method to handle actions.
    static func parseAction(from response: UNNotificationResponse) -> HandledAction? {
        parseAction(actionIdentifier: response.actionIdentifier)
    }

    static func parseAction(actionIdentifier: String) -> HandledAction? {
        switch actionIdentifier {
        case IDs.enterAction, UNNotificationDefaultActionIdentifier: return .enter
        case IDs.skipAction: return .skip
        case IDs.snooze15Action: return .snooze(minutes: 15)
        case IDs.snooze30Action: return .snooze(minutes: 30)
        case IDs.snooze60Action: return .snooze(minutes: 60)
        default: return nil
        }
    }

    enum HandledAction: Sendable, Equatable {
        case enter
        case skip
        case snooze(minutes: Int)
    }

    // MARK: - Private helpers
    private func makeContent(title: String, body: String, categoryIdentifier: String, userInfo: [AnyHashable: Any] = [:]) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = UNNotificationSound(named: UNNotificationSoundName("alarm-tone.caf"))
        content.categoryIdentifier = categoryIdentifier
        content.badge = 1  // Lights the icon badge when the notification fires; real count is set by TodayViewModel on app open.
        if !userInfo.isEmpty { content.userInfo = userInfo }
        return content
    }

    private func scheduleGlucoseCycle(
        configuration: GlucoseCycleConfiguration,
        startDate: Date,
        numberOfDays: Int,
        dayRolloverMinutes: Int
    ) async throws {
        let cappedDays = await effectiveWindowDays(
            remindersPerDay: 2,
            requestedWindowDays: numberOfDays
        )
        guard cappedDays > 0 else { return }
        let calendar = self.calendar
        let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
        let startOfWindow = boundary.logicalDay(containing: startDate)

        // Snapshot pending IDs once so we can skip re-adding cycle slots that
        // already have a user-shifted one-off pending for the same slot/day.
        // This prevents a race where scheduleAllNotifications is called after
        // the user logs a before-meal measurement off-schedule: the shifted
        // after-meal reminder (e.g. 21:00) would survive removeAll because it
        // contains ".shifted.", but the cycle scheduler would blindly add the
        // original time (e.g. 20:30) back, causing two pushes for one slot.
        let pendingIDs = Set(await center.pendingRequestIdentifiers())

        for dayOffset in 0..<cappedDays {
            guard let day = calendar.date(byAdding: .day, value: dayOffset, to: startOfWindow) else { continue }
            let reminders = GlucoseCyclePlanner.reminders(on: day, configuration: configuration, calendar: calendar)
                .map { movedIntoLogicalDay($0, boundary: boundary) }
                .filter { $0.date >= startDate }

            for reminder in reminders {
                let payload = cycleNotificationPayload(for: reminder)

                // Skip after-meal cycle slots that have a user-shifted one-off
                // already pending for the same meal slot on the same day.
                // The shifted identifier format is: "{prefix}shifted.{slot}.d{yyyyMMdd}.{hhmm}"
                // We match the day-level prefix to cover any shift time.
                if reminder.measurementType == .afterMeal2h, payload.mealSlot != .none {
                    let parts = calendar.dateComponents([.year, .month, .day], from: reminder.date)
                    let y = parts.year ?? 0
                    let mo = parts.month ?? 0
                    let d = parts.day ?? 0
                    let shiftedDayPrefix = "\(IDs.glucoseAfterPrefix)shifted.\(payload.mealSlot.rawValue)"
                        + ".d\(String(format: "%04d", y))\(String(format: "%02d", mo))\(String(format: "%02d", d))"
                    if pendingIDs.contains(where: { $0.hasPrefix(shiftedDayPrefix) }) {
                        continue
                    }
                }

                let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.date)
                let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
                let request = UNNotificationRequest(
                    identifier: cycleIdentifier(prefix: payload.prefix, at: reminder.date, calendar: calendar),
                    content: makeContent(
                        title: payload.title,
                        body: payload.body,
                        categoryIdentifier: payload.categoryIdentifier,
                        userInfo: quickEntryUserInfo(
                            mealSlot: payload.mealSlot,
                            measurementType: payload.measurementType
                        )
                    ),
                    trigger: trigger
                )
                _ = await center.addOrReplace(request: request)
            }
        }
    }

    private func scheduleGlucoseBeforeMeal(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int,
        windowDaysOverride: Int?
    ) async throws {
        guard isEnabled else { return }
        let items: [(String, String, Int, Int, MealSlot)] = [
            (
                L10n.notificationGlucoseBeforeBreakfastTitle,
                L10n.notificationGlucoseBeforeBreakfastBody,
                breakfast.hour ?? 0,
                breakfast.minute ?? 0,
                .breakfast
            ),
            (
                L10n.notificationGlucoseBeforeLunchTitle,
                L10n.notificationGlucoseBeforeLunchBody,
                lunch.hour ?? 0,
                lunch.minute ?? 0,
                .lunch
            ),
            (
                L10n.notificationGlucoseBeforeDinnerTitle,
                L10n.notificationGlucoseBeforeDinnerBody,
                dinner.hour ?? 0,
                dinner.minute ?? 0,
                .dinner
            )
        ]

        let windowDays = await effectiveWindowDays(
            remindersPerDay: items.count,
            requestedWindowDays: windowDaysOverride
        )
        guard windowDays > 0 else { return }

        let baseNow = now()
        let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
        for day in upcomingSchedulingDays(from: baseNow, windowDays: windowDays, boundary: boundary) {
            for (title, body, hour, minute, mealSlot) in items {
                guard let fireDate = boundary.slotDate(on: day, hour: hour, minute: minute), fireDate > baseNow else { continue }
                let dc = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
                let id = cycleIdentifier(prefix: IDs.glucoseBeforePrefix, at: fireDate, calendar: calendar)
                let content = makeContent(
                    title: title,
                    body: body,
                    categoryIdentifier: IDs.glucoseBeforeCategory,
                    userInfo: quickEntryUserInfo(mealSlot: mealSlot, measurementType: .beforeMeal)
                )
                let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
                _ = await center.addOrReplace(request: request)
            }
        }
    }

    private func scheduleGlucoseAfterMeal2h(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int,
        windowDaysOverride: Int?
    ) async throws {
        guard isEnabled else { return }
        let items: [(String, String, Int, Int, MealSlot)] = [
            (
                L10n.notificationGlucoseAfterBreakfast2hTitle,
                L10n.notificationGlucoseAfterBreakfast2hBody,
                breakfast.hour ?? 0,
                breakfast.minute ?? 0,
                .breakfast
            ),
            (
                L10n.notificationGlucoseAfterLunch2hTitle,
                L10n.notificationGlucoseAfterLunch2hBody,
                lunch.hour ?? 0,
                lunch.minute ?? 0,
                .lunch
            ),
            (
                L10n.notificationGlucoseAfterDinner2hTitle,
                L10n.notificationGlucoseAfterDinner2hBody,
                dinner.hour ?? 0,
                dinner.minute ?? 0,
                .dinner
            )
        ]

        let windowDays = await effectiveWindowDays(
            remindersPerDay: items.count,
            requestedWindowDays: windowDaysOverride
        )
        guard windowDays > 0 else { return }

        let baseNow = now()
        let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
        for day in upcomingSchedulingDays(from: baseNow, windowDays: windowDays, boundary: boundary) {
            for (title, body, baseHour, baseMinute, mealSlot) in items {
                guard let mealDate = scheduleDate(on: day, hour: baseHour, minute: baseMinute),
                      let afterDate = calendar.date(byAdding: .hour, value: 2, to: mealDate)
                else { continue }
                let fireDate = boundary.movedIntoLogicalDay(afterDate, measurementType: .afterMeal2h)
                guard fireDate > baseNow else { continue }

                let dc = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
                let id = cycleIdentifier(prefix: IDs.glucoseAfterPrefix, at: fireDate, calendar: calendar)
                let content = makeContent(
                    title: title,
                    body: body,
                    categoryIdentifier: IDs.glucoseAfterCategory,
                    userInfo: quickEntryUserInfo(mealSlot: mealSlot, measurementType: .afterMeal2h)
                )
                let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
                _ = await center.addOrReplace(request: request)
            }
        }
    }

    private func scheduleGlucoseBedtime(
        isEnabled: Bool,
        time: DateComponents?,
        dayRolloverMinutes: Int,
        windowDaysOverride: Int?
    ) async throws {
        guard isEnabled, let time else { return }
        let windowDays = await effectiveWindowDays(
            remindersPerDay: 1,
            requestedWindowDays: windowDaysOverride
        )
        guard windowDays > 0 else { return }

        let baseNow = now()
        let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
        for day in upcomingSchedulingDays(from: baseNow, windowDays: windowDays, boundary: boundary) {
            guard
                let fireDate = boundary.slotDate(on: day, hour: time.hour ?? 0, minute: time.minute ?? 0),
                fireDate > baseNow
            else { continue }
            let dc = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: dc, repeats: false)
            let id = cycleIdentifier(prefix: IDs.glucoseBedtimePrefix, at: fireDate, calendar: calendar)
            let content = makeContent(
                title: L10n.notificationGlucoseBedtimeTitle,
                body: L10n.notificationGlucoseBedtimeBody,
                categoryIdentifier: IDs.glucoseBedtimeCategory,
                userInfo: quickEntryUserInfo(mealSlot: .none, measurementType: .bedtime)
            )
            let request = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
            _ = await center.addOrReplace(request: request)
        }
    }

    private func cycleNotificationPayload(
        for reminder: GlucoseCycleReminder
    ) -> (
        title: String,
        body: String,
        categoryIdentifier: String,
        prefix: String,
        mealSlot: MealSlot,
        measurementType: GlucoseMeasurementType
    ) {
        switch (reminder.measurementType, reminder.mealSlot) {
        case (.beforeMeal, .breakfast):
            return (
                L10n.notificationGlucoseBeforeBreakfastTitle,
                L10n.notificationGlucoseBeforeBreakfastBody,
                IDs.glucoseBeforeCategory,
                IDs.glucoseBeforePrefix,
                .breakfast,
                .beforeMeal
            )
        case (.beforeMeal, .lunch):
            return (
                L10n.notificationGlucoseBeforeLunchTitle,
                L10n.notificationGlucoseBeforeLunchBody,
                IDs.glucoseBeforeCategory,
                IDs.glucoseBeforePrefix,
                .lunch,
                .beforeMeal
            )
        case (.beforeMeal, .dinner):
            return (
                L10n.notificationGlucoseBeforeDinnerTitle,
                L10n.notificationGlucoseBeforeDinnerBody,
                IDs.glucoseBeforeCategory,
                IDs.glucoseBeforePrefix,
                .dinner,
                .beforeMeal
            )
        case (.afterMeal2h, .breakfast):
            return (
                L10n.notificationGlucoseAfterBreakfast2hTitle,
                L10n.notificationGlucoseAfterBreakfast2hBody,
                IDs.glucoseAfterCategory,
                IDs.glucoseAfterPrefix,
                .breakfast,
                .afterMeal2h
            )
        case (.afterMeal2h, .lunch):
            return (
                L10n.notificationGlucoseAfterLunch2hTitle,
                L10n.notificationGlucoseAfterLunch2hBody,
                IDs.glucoseAfterCategory,
                IDs.glucoseAfterPrefix,
                .lunch,
                .afterMeal2h
            )
        case (.afterMeal2h, .dinner):
            return (
                L10n.notificationGlucoseAfterDinner2hTitle,
                L10n.notificationGlucoseAfterDinner2hBody,
                IDs.glucoseAfterCategory,
                IDs.glucoseAfterPrefix,
                .dinner,
                .afterMeal2h
            )
        case (.bedtime, _):
            return (
                L10n.notificationGlucoseBedtimeTitle,
                L10n.notificationGlucoseBedtimeBody,
                IDs.glucoseBedtimeCategory,
                IDs.glucoseBedtimePrefix,
                .none,
                .bedtime
            )
        default:
            return (
                L10n.notificationGlucoseBedtimeTitle,
                L10n.notificationGlucoseBedtimeBody,
                IDs.glucoseBedtimeCategory,
                IDs.glucoseBedtimePrefix,
                .none,
                .bedtime
            )
        }
    }

    private func quickEntryUserInfo(
        mealSlot: MealSlot,
        measurementType: GlucoseMeasurementType
    ) -> [AnyHashable: Any] {
        [
            "mealSlot": mealSlot.rawValue,
            "measurementType": measurementType.rawValue,
        ]
    }

    // MARK: - Joint scheduling helpers

    private struct ReminderCandidate {
        let fireDate: Date
        let request: UNNotificationRequest
    }

    private func bloodPressureCandidates(schedule: BloodPressureSchedule, after baseNow: Date) -> [ReminderCandidate] {
        let weekdays = Set(schedule.activeWeekdays.filter { (1...7).contains($0) })
        let times = Set(schedule.times)
        guard !weekdays.isEmpty, !times.isEmpty else { return [] }

        var candidates: [ReminderCandidate] = []
        let boundary = dayBoundary(rolloverMinutes: schedule.dayRolloverMinutes)
        for day in upcomingSchedulingDays(from: baseNow, windowDays: schedulingWindowDays, boundary: boundary) {
            guard weekdays.contains(calendar.component(.weekday, from: day)) else { continue }
            for minutes in times {
                let hm = minutesToHourMinute(minutes)
                guard let fireDate = boundary.slotDate(on: day, hour: hm.hour, minute: hm.minute), fireDate > baseNow else {
                    continue
                }
                let content = makeContent(
                    title: L10n.notificationBPTitle,
                    body: L10n.notificationBPBody,
                    categoryIdentifier: IDs.bpCategory
                )
                candidates.append(
                    ReminderCandidate(
                        fireDate: fireDate,
                        request: oneShotRequest(prefix: IDs.bpPrefix, at: fireDate, content: content)
                    )
                )
            }
        }
        return candidates
    }

    private func glucoseCandidates(
        schedule: GlucoseSchedule,
        after baseNow: Date,
        pendingIDs: Set<String>
    ) -> [ReminderCandidate] {
        let reminders: [GlucoseCycleReminder]
        switch schedule {
        case let .daily(breakfast, lunch, dinner, enableBeforeMeal, enableAfterMeal2h, bedtimeTime, dayRolloverMinutes):
            let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
            let meals: [(slot: MealSlot, time: DateComponents)] = [
                (.breakfast, breakfast), (.lunch, lunch), (.dinner, dinner),
            ]
            let days = glucoseSchedulingDays(from: baseNow, windowDays: schedulingWindowDays, boundary: boundary)
            reminders = days.flatMap { day in
                var dayReminders: [GlucoseCycleReminder] = []
                for meal in meals {
                    guard let mealDate = scheduleDate(on: day, hour: meal.time.hour ?? 0, minute: meal.time.minute ?? 0)
                    else { continue }
                    if enableBeforeMeal {
                        dayReminders.append(
                            GlucoseCycleReminder(mealSlot: meal.slot, measurementType: .beforeMeal, date: mealDate)
                        )
                    }
                    if enableAfterMeal2h, let afterDate = calendar.date(byAdding: .hour, value: 2, to: mealDate) {
                        dayReminders.append(
                            GlucoseCycleReminder(mealSlot: meal.slot, measurementType: .afterMeal2h, date: afterDate)
                        )
                    }
                }
                if let bedtimeTime,
                   let bedtimeDate = scheduleDate(on: day, hour: bedtimeTime.hour ?? 0, minute: bedtimeTime.minute ?? 0) {
                    dayReminders.append(
                        GlucoseCycleReminder(mealSlot: .none, measurementType: .bedtime, date: bedtimeDate)
                    )
                }
                return dayReminders.map { movedIntoLogicalDay($0, boundary: boundary) }
            }
        case let .cycle(configuration, numberOfDays, dayRolloverMinutes):
            let boundary = dayBoundary(rolloverMinutes: dayRolloverMinutes)
            let windowDays = max(0, min(schedulingWindowDays, numberOfDays))
            let days = glucoseSchedulingDays(from: baseNow, windowDays: windowDays, boundary: boundary)
            reminders = days.flatMap { day in
                GlucoseCyclePlanner.reminders(on: day, configuration: configuration, calendar: calendar)
                    .map { movedIntoLogicalDay($0, boundary: boundary) }
            }
        }

        // Matched before elapsed reminders are dropped: a one-off standing in for one of them must not
        // take the next day's instead.
        let replaced = remindersReplacedByShiftedOneOffs(reminders, pendingIDs: pendingIDs)
        return reminders.enumerated().compactMap { index, reminder in
            // A user-shifted after-meal one-off already stands in for a replaced reminder;
            // planning the original time too would ring twice for one slot.
            guard reminder.date > baseNow, !replaced.contains(index) else { return nil }
            let payload = cycleNotificationPayload(for: reminder)
            let content = makeContent(
                title: payload.title,
                body: payload.body,
                categoryIdentifier: payload.categoryIdentifier,
                userInfo: quickEntryUserInfo(mealSlot: payload.mealSlot, measurementType: payload.measurementType)
            )
            return ReminderCandidate(
                fireDate: reminder.date,
                request: oneShotRequest(prefix: payload.prefix, at: reminder.date, content: content)
            )
        }
    }

    /// Positions in `reminders` of the after-meal reminders that pending shifted one-offs
    /// (`…shifted.<meal>.dYYYYMMDD.HHMM`) and their snoozes stand in for. Each one-off replaces the
    /// reminder of its meal planned nearest to it: the day the value was logged doesn't tell the slot,
    /// as it may be on the other side of midnight from the planned meal time.
    private func remindersReplacedByShiftedOneOffs(
        _ reminders: [GlucoseCycleReminder],
        pendingIDs: Set<String>
    ) -> Set<Int> {
        let prefix = "\(IDs.glucoseAfterPrefix)shifted."
        return Set(pendingIDs.compactMap { id -> Int? in
            guard id.hasPrefix(prefix) else { return nil }
            let parts = rootIdentifier(id).dropFirst(prefix.count).split(separator: ".")
            guard
                parts.count == 3,
                let mealSlot = MealSlot(rawValue: String(parts[0])),
                let day = Int(parts[1].dropFirst()),
                let time = Int(parts[2]),
                let fireDate = calendar.date(from: DateComponents(
                    year: day / 10_000,
                    month: day / 100 % 100,
                    day: day % 100,
                    hour: time / 100,
                    minute: time % 100
                ))
            else { return nil }
            let distance = { (index: Int) in abs(reminders[index].date.timeIntervalSince(fireDate)) }
            return reminders.indices
                .filter { index in
                    reminders[index].measurementType == .afterMeal2h
                        && reminders[index].mealSlot == mealSlot
                        && distance(index) <= Self.maxShiftedReminderDistance
                }
                .min { distance($0) < distance($1) }
        })
    }

    /// The scheduling window preceded by the previous logical day, whose late dinner can have its
    /// after-meal reminder still ahead past the end of that day: a reschedule made in between must plan
    /// it again. The rest of that day is in the past and is dropped with the other elapsed reminders.
    private func glucoseSchedulingDays(from referenceDate: Date, windowDays: Int, boundary: DayBoundary) -> [Date] {
        let days = upcomingSchedulingDays(from: referenceDate, windowDays: windowDays, boundary: boundary)
        guard let first = days.first, let previous = calendar.date(byAdding: .day, value: -1, to: first) else {
            return days
        }
        return [previous] + days
    }

    private func oneShotRequest(
        prefix: String,
        at fireDate: Date,
        content: UNNotificationContent
    ) -> UNNotificationRequest {
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
        return UNNotificationRequest(
            identifier: cycleIdentifier(prefix: prefix, at: fireDate, calendar: calendar),
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        )
    }

    /// Identifier of the planned request for `slot`; the same one `cancelPlanned…Notification` removes.
    private func plannedIdentifier(for slot: ScheduledReminder) -> String {
        switch slot.kind {
        case .bloodPressure:
            cycleIdentifier(prefix: IDs.bpPrefix, at: slot.date, calendar: calendar)
        case .glucose(_, let measurementType):
            cycleIdentifier(prefix: glucosePrefix(for: measurementType), at: slot.date, calendar: calendar)
        }
    }

    private func minutesToHourMinute(_ minutes: Int) -> (hour: Int, minute: Int) {
        let hour = (minutes / 60) % 24
        let minute = minutes % 60
        return (hour, minute)
    }

    private func dayBoundary(rolloverMinutes: Int) -> DayBoundary {
        DayBoundary(rolloverMinutes: rolloverMinutes, calendar: calendar)
    }

    private func movedIntoLogicalDay(
        _ reminder: GlucoseCycleReminder,
        boundary: DayBoundary
    ) -> GlucoseCycleReminder {
        GlucoseCycleReminder(
            mealSlot: reminder.mealSlot,
            measurementType: reminder.measurementType,
            date: boundary.movedIntoLogicalDay(reminder.date, measurementType: reminder.measurementType)
        )
    }

    /// Logical days to plan, starting with the current one: before the rollover that is still
    /// yesterday's date, whose remaining slots are ahead.
    private func upcomingSchedulingDays(from referenceDate: Date, windowDays: Int, boundary: DayBoundary) -> [Date] {
        guard windowDays > 0 else { return [] }
        let startDay = boundary.logicalDay(containing: referenceDate)
        return (0..<windowDays).compactMap { dayOffset in
            calendar.date(byAdding: .day, value: dayOffset, to: startDay)
        }
    }

    private func effectiveWindowDays(
        remindersPerDay: Int,
        requestedWindowDays: Int?
    ) async -> Int {
        guard remindersPerDay > 0 else { return 0 }
        let requestedDays = max(0, min(schedulingWindowDays, requestedWindowDays ?? schedulingWindowDays))
        guard requestedDays > 0 else { return 0 }

        let capacity = await remainingPendingRequestCapacity()
        guard capacity > 0 else { return 0 }

        let cappedByCapacity = capacity / remindersPerDay
        guard cappedByCapacity > 0 else { return 0 }
        return min(requestedDays, cappedByCapacity)
    }

    private func remainingPendingRequestCapacity() async -> Int {
        let currentPending = await center.pendingRequestIdentifiers().count
        return max(0, Self.maxPendingNotificationRequests - currentPending)
    }

    private func reservePendingCapacityForOneOff(excluding identifier: String) async {
        let pending = await center.pendingNotificationRecords()
        guard pending.count >= Self.maxPendingNotificationRequests else { return }

        let evictionCandidate = pending
            .filter { $0.identifier != identifier }
            .max { lhs, rhs in
                (lhs.nextTriggerDate ?? .distantFuture) < (rhs.nextTriggerDate ?? .distantFuture)
            }

        guard let evictionCandidate else { return }
        center.removePendingNotificationRequests(withIdentifiers: [evictionCandidate.identifier])
    }

    private func scheduleDate(on day: Date, hour: Int, minute: Int) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day], from: day)
        comps.hour = hour
        comps.minute = minute
        comps.second = 0
        return calendar.date(from: comps)
    }

    private func identifier(prefix: String, components: DateComponents, weekday: Int? = nil) -> String {
        let h = components.hour ?? 0
        let m = components.minute ?? 0
        if let w = weekday { return "\(prefix)w\(w).\(String(format: "%02d", h))\(String(format: "%02d", m))" }
        return "\(prefix)\(String(format: "%02d", h))\(String(format: "%02d", m))"
    }

    private func cycleIdentifier(prefix: String, at date: Date, calendar: Calendar) -> String {
        prefix + slotToken(at: date, calendar: calendar)
    }

    /// Day/time part of dated identifiers: `dYYYYMMDD.HHMM`.
    private func slotToken(at date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let y = parts.year ?? 0
        let mo = parts.month ?? 0
        let d = parts.day ?? 0
        let h = parts.hour ?? 0
        let m = parts.minute ?? 0
        return "d\(String(format: "%04d", y))\(String(format: "%02d", mo))\(String(format: "%02d", d)).\(String(format: "%02d", h))\(String(format: "%02d", m))"
    }

    /// Removes pending and delivered notifications of a planned slot that has just been logged:
    /// the slot's own requests (`baseIDs`) and their snoozed copies (`<id>.snooze.N`, possibly chained).
    private func removePlannedSlotNotifications(baseIDs: Set<String>) async {
        let belongsToSlot: (String) -> Bool = { id in baseIDs.contains(rootIdentifier(id)) }

        let pendingToRemove = await center.pendingRequestIdentifiers().filter(belongsToSlot)
        if !pendingToRemove.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: pendingToRemove)
        }

        let deliveredToRemove = await center.deliveredNotificationIdentifiers().filter(belongsToSlot)
        if !deliveredToRemove.isEmpty {
            center.removeDeliveredNotifications(withIdentifiers: deliveredToRemove)
        }
    }

    /// Identifier of the planned reminder a snoozed copy (`<id>.snooze.N`, possibly chained) came from.
    private func rootIdentifier(_ id: String) -> String {
        id.range(of: ".snooze.").map { String(id[..<$0.lowerBound]) } ?? id
    }

    private func glucosePrefix(for measurementType: GlucoseMeasurementType) -> String {
        switch measurementType {
        case .beforeMeal:
            IDs.glucoseBeforePrefix
        case .afterMeal2h:
            IDs.glucoseAfterPrefix
        case .bedtime:
            IDs.glucoseBedtimePrefix
        }
    }

    private func scheduledReminder(
        categoryIdentifier: String,
        title: String,
        mealSlotRawValue: String?,
        measurementTypeRawValue: String?,
        at date: Date
    ) -> ScheduledReminder? {
        switch categoryIdentifier {
        case IDs.bpCategory:
            return ScheduledReminder(kind: .bloodPressure, date: date)
        case IDs.glucoseBedtimeCategory:
            return ScheduledReminder(kind: .glucose(mealSlot: .none, measurementType: .bedtime), date: date)
        case IDs.glucoseBeforeCategory, IDs.glucoseAfterCategory:
            let measurementType: GlucoseMeasurementType
            if let raw = measurementTypeRawValue, let parsed = GlucoseMeasurementType(rawValue: raw) {
                measurementType = parsed
            } else {
                measurementType = (categoryIdentifier == IDs.glucoseBeforeCategory) ? .beforeMeal : .afterMeal2h
            }

            guard let mealSlot = resolveMealSlot(rawValue: mealSlotRawValue, title: title) else { return nil }
            return ScheduledReminder(
                kind: .glucose(mealSlot: mealSlot, measurementType: measurementType),
                date: date
            )
        default:
            return nil
        }
    }

    private func shouldPreservePendingRequestOnStartup(_ identifier: String) -> Bool {
        identifier.contains(".snooze.") || identifier.contains(".shifted.")
    }

    private func resolveMealSlot(rawValue: String?, title: String) -> MealSlot? {
        if let rawValue, let slot = MealSlot(rawValue: rawValue) {
            return slot
        }

        switch title {
        case L10n.notificationGlucoseBeforeBreakfastTitle, L10n.notificationGlucoseAfterBreakfast2hTitle:
            return .breakfast
        case L10n.notificationGlucoseBeforeLunchTitle, L10n.notificationGlucoseAfterLunch2hTitle:
            return .lunch
        case L10n.notificationGlucoseBeforeDinnerTitle, L10n.notificationGlucoseAfterDinner2hTitle:
            return .dinner
        default:
            return nil
        }
    }

    private func deduplicate(reminders: [ScheduledReminder], calendar: Calendar) -> [ScheduledReminder] {
        struct ReminderKey: Hashable {
            let kind: String
            let mealSlot: String
            let measurementType: String
            let year: Int
            let month: Int
            let day: Int
            let hour: Int
            let minute: Int
        }

        var unique: [ReminderKey: ScheduledReminder] = [:]
        for reminder in reminders {
            let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: reminder.date)
            let (kind, mealSlot, measurementType): (String, String, String) = {
                switch reminder.kind {
                case .bloodPressure:
                    return ("bp", "none", "none")
                case .glucose(let mealSlot, let measurementType):
                    return ("glucose", mealSlot.rawValue, measurementType.rawValue)
                }
            }()
            let key = ReminderKey(
                kind: kind,
                mealSlot: mealSlot,
                measurementType: measurementType,
                year: components.year ?? 0,
                month: components.month ?? 0,
                day: components.day ?? 0,
                hour: components.hour ?? 0,
                minute: components.minute ?? 0
            )
            let existing = unique[key]
            if existing == nil || reminder.date < (existing?.date ?? reminder.date) {
                unique[key] = reminder
            }
        }
        return Array(unique.values)
    }

    private func removeAll(withPrefixes prefixes: [String], preservingOneOff: Bool = false) async {
        let pendingIDs = await center.pendingRequestIdentifiers()
            .filter { id in
                prefixes.contains(where: { id.hasPrefix($0) })
                    && !(preservingOneOff && shouldPreservePendingRequestOnStartup(id))
            }
        center.removePendingNotificationRequests(withIdentifiers: pendingIDs)

        // A reschedule leaves delivered reminders alone: today's unlogged ones must stay in
        // Notification Center. `removeDeliveredNotifications(notMatching:)` drops the rest.
        guard !preservingOneOff else { return }
        let deliveredIDs = await center.deliveredNotificationIdentifiers()
            .filter { id in prefixes.contains(where: { id.hasPrefix($0) }) }
        center.removeDeliveredNotifications(withIdentifiers: deliveredIDs)
    }
}

private func nextDate(matching components: DateComponents, from base: Date = Date(), calendar: Calendar = .current) -> Date? {
    var comps = DateComponents()
    comps.hour = components.hour
    comps.minute = components.minute
    return calendar.nextDate(after: base, matching: comps, matchingPolicy: .nextTime, direction: .forward)
}
