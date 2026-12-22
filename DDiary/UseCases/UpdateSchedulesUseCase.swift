import Foundation
import OSLog

@MainActor
public protocol SchedulesUpdating {
    func scheduleFromCurrentSettings() async throws
}

@MainActor
public final class UpdateSchedulesUseCase: SchedulesUpdating {
    private enum UserSurfacePolicy: String {
        // Reserved for future surface policies (e.g. alert, toast).
        case suppressed
    }

    private let settingsRepository: any SettingsRepository
    private let notificationsRepository: any NotificationsRepository
    private let analyticsRepository: any AnalyticsRepository
    /// Tells which of today's slots already have a value, so a reschedule does not bring their reminders back.
    private let todayOverviewUseCase: GetTodayOverviewUseCase?
    private let now: () -> Date
    private let calendar: Calendar
    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "DDiary",
        category: "UpdateSchedulesUseCase"
    )
    // Read once at init — ProcessInfo is immutable after process launch.
    private let isUITesting: Bool
    /// Start of the calendar day of the last successful scheduling run; `nil` until the schedule
    /// was built in this process.
    private var lastScheduledDay: Date?
    private var isRefreshing = false

    public init(
        settingsRepository: any SettingsRepository,
        notificationsRepository: any NotificationsRepository,
        analyticsRepository: any AnalyticsRepository,
        todayOverviewUseCase: GetTodayOverviewUseCase? = nil,
        now: @escaping () -> Date = { Date() },
        calendar: Calendar = .current
    ) {
        self.settingsRepository = settingsRepository
        self.notificationsRepository = notificationsRepository
        self.analyticsRepository = analyticsRepository
        self.todayOverviewUseCase = todayOverviewUseCase
        self.now = now
        self.calendar = calendar
        self.isUITesting = ProcessInfo.processInfo.arguments.contains("UITESTING")
            || ProcessInfo.processInfo.environment["UITESTING"] == "1"
    }

    /// Request authorization (if needed) and schedule all notifications from the current settings.
    /// Call this on app launch after setting up categories and a delegate.
    public func requestAuthorizationAndSchedule() async {
        guard !isUITesting else { return }
        do {
            let granted = try await notificationsRepository.requestAuthorization()
            guard granted else { return }
            let settings = try await settingsRepository.getOrCreate()
            try await scheduleAll(settings: settings)
        } catch {
            log(error, operation: "requestAuthorizationAndSchedule", policy: .suppressed)
        }
    }

    /// Extends the schedule when the app returns to the foreground on a later calendar day than the
    /// last scheduling run: the system keeps only the nearest reminders, so the horizon has to move
    /// forward while the app stays in memory. Does nothing otherwise, and never asks for authorization
    /// or logs schedule analytics.
    public func refreshSchedulesIfDayChanged() async {
        guard !isUITesting, !isRefreshing else { return }
        // Not scheduled in this process yet: the launch path (permission request included) owns that.
        guard let lastScheduledDay else { return }
        guard !calendar.isDate(lastScheduledDay, inSameDayAs: now()) else { return }

        isRefreshing = true
        defer { isRefreshing = false }
        do {
            let settings = try await settingsRepository.getOrCreate()
            try await scheduleAll(settings: settings)
        } catch {
            log(error, operation: "refreshSchedulesIfDayChanged", policy: .suppressed)
        }
    }

    /// Reschedules both BP and Glucose notifications using the current settings from the repository.
    /// Call this after saving settings.
    public func scheduleFromCurrentSettings() async throws {
        do {
            let settings = try await settingsRepository.getOrCreate()
            try await ensureCycleAnchorIfNeeded(settings: settings)
            try await scheduleAll(settings: settings)
            await analyticsRepository.logScheduleUpdated(kind: .bloodPressure)
            await analyticsRepository.logScheduleUpdated(kind: .glucose)
        } catch {
            let reason = String(describing: error)
            await analyticsRepository.logScheduleUpdateFailed(kind: .bloodPressure, reason: reason)
            await analyticsRepository.logScheduleUpdateFailed(kind: .glucose, reason: reason)
            throw error
        }
    }

    private func scheduleAll(settings: UserSettings) async throws {
        let scheduledAt = now()
        let completed = await completedSlots(at: scheduledAt)
        try await notificationsRepository.scheduleAllNotifications(settings: settings, skipping: completed)
        lastScheduledDay = calendar.startOfDay(for: scheduledAt)
    }

    /// Slots that must not get a planned reminder again: the ones of today and of the previous day
    /// (its after-meal reminder can still be ahead past midnight) that already have a value.
    private func completedSlots(at date: Date) async -> [ScheduledReminder] {
        guard let todayOverviewUseCase else { return [] }
        // Today goes first: a missing cycle anchor is persisted from the day being computed.
        let today = await todayOverviewUseCase.compute(today: date)
        var slots = completedSlots(in: today)

        guard let previousDate = calendar.date(byAdding: .day, value: -1, to: date) else { return slots }
        let previous = await todayOverviewUseCase.compute(today: previousDate)
        slots += completedSlots(in: previous)
        // A moved after-meal reminder that has already fired is no longer pending, so nothing else
        // tells the scheduler that it replaced the one at the planned time.
        if !previous.isFallback {
            slots += previous.glucoseSlots
                .filter { !$0.completed && $0.date <= date && abs($0.date.timeIntervalSince($0.plannedDate)) >= 60 }
                .map { slot in
                    let kind = ScheduledReminder.Kind.glucose(mealSlot: slot.mealSlot, measurementType: slot.measurementType)
                    return ScheduledReminder(kind: kind, date: slot.plannedDate)
                }
        }
        return slots
    }

    /// Slots of `overview` that already have a value, including the planned time of moved after-meal slots.
    private func completedSlots(in overview: TodayOverview) -> [ScheduledReminder] {
        // A fallback overview carries no completion data.
        guard !overview.isFallback else { return [] }

        var slots = overview.bpSlots
            .filter(\.completed)
            .map { ScheduledReminder(kind: .bloodPressure, date: $0.date) }
        for slot in overview.glucoseSlots where slot.completed {
            let kind = ScheduledReminder.Kind.glucose(mealSlot: slot.mealSlot, measurementType: slot.measurementType)
            slots.append(ScheduledReminder(kind: kind, date: slot.date))
            if slot.plannedDate != slot.date {
                slots.append(ScheduledReminder(kind: kind, date: slot.plannedDate))
            }
        }
        return slots
    }

    private func ensureCycleAnchorIfNeeded(settings: UserSettings) async throws {
        guard settings.enableDailyCycleMode else { return }
        guard settings.dailyCycleAnchorDate == nil else { return }
        settings.dailyCycleAnchorDate = GlucoseCyclePlanner.fallbackAnchorDate(
            currentCycleIndex: settings.currentCycleIndex
        )
        try await settingsRepository.save(settings)
    }

    private func log(_ error: Error, operation: String, policy: UserSurfacePolicy) {
        logger.error(
            "\(operation, privacy: .public) failed. user_surface=\(policy.rawValue, privacy: .public) error=\(String(describing: error), privacy: .public)"
        )
    }
}
