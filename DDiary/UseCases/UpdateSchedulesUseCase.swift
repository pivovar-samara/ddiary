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
    /// The most recently requested scheduling run; the next one starts after it finishes.
    private var lastSchedulingRun: Task<Void, any Error>?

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
            // Outside the queue: an open system prompt must not hold back a reschedule after a save.
            let granted = try await notificationsRepository.requestAuthorization()
            guard granted else { return }
            try await runSerialized {
                let settings = try await self.settingsRepository.getOrCreate()
                try await self.scheduleAll(settings: settings)
            }
        } catch {
            log(error, operation: "requestAuthorizationAndSchedule", policy: .suppressed)
        }
    }

    /// Extends the schedule when the app returns to the foreground on a later calendar day than the
    /// last scheduling run: the system keeps only the nearest reminders, so the horizon has to move
    /// forward while the app stays in memory. Does nothing otherwise, and never asks for authorization
    /// or logs schedule analytics.
    public func refreshSchedulesIfDayChanged() async {
        guard !isUITesting else { return }
        do {
            try await runSerialized {
                // Checked after the earlier runs: one of them may have built today's schedule.
                // Not scheduled in this process yet: the launch path (permission request included) owns that.
                guard let lastScheduledDay = self.lastScheduledDay else { return }
                guard !self.calendar.isDate(lastScheduledDay, inSameDayAs: self.now()) else { return }
                let settings = try await self.settingsRepository.getOrCreate()
                try await self.scheduleAll(settings: settings)
            }
        } catch {
            log(error, operation: "refreshSchedulesIfDayChanged", policy: .suppressed)
        }
    }

    /// Reschedules both BP and Glucose notifications using the current settings from the repository.
    /// Call this after saving settings.
    public func scheduleFromCurrentSettings() async throws {
        do {
            try await runSerialized {
                let settings = try await self.settingsRepository.getOrCreate()
                try await self.ensureCycleAnchorIfNeeded(settings: settings)
                try await self.scheduleAll(settings: settings)
            }
            await analyticsRepository.logScheduleUpdated(kind: .bloodPressure)
            await analyticsRepository.logScheduleUpdated(kind: .glucose)
        } catch {
            let reason = String(describing: error)
            await analyticsRepository.logScheduleUpdateFailed(kind: .bloodPressure, reason: reason)
            await analyticsRepository.logScheduleUpdateFailed(kind: .glucose, reason: reason)
            throw error
        }
    }

    /// Runs `operation` once every run requested earlier has finished, whether it succeeded or not.
    /// Runs would otherwise interleave at their suspension points, and an older one could add
    /// reminders from outdated settings after a newer one has rebuilt the schedule.
    private func runSerialized(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let previous = lastSchedulingRun
        let run = Task {
            _ = await previous?.result
            try await operation()
        }
        lastSchedulingRun = run
        try await run.value
    }

    private func scheduleAll(settings: UserSettings) async throws {
        let scheduledAt = now()
        let completed = await completedSlots(at: scheduledAt)
        try await notificationsRepository.scheduleAllNotifications(settings: settings, skipping: completed)
        lastScheduledDay = calendar.startOfDay(for: scheduledAt)
    }

    /// Slots that must not get a planned reminder again: the ones of today and of the previous day
    /// (its after-meal reminder can still be ahead past midnight) that already have a value or whose
    /// moved after-meal reminder has already fired.
    private func completedSlots(at date: Date) async -> [ScheduledReminder] {
        guard let todayOverviewUseCase else { return [] }
        // Today goes first: a missing cycle anchor is persisted from the day being computed.
        let today = await todayOverviewUseCase.compute(today: date)
        var slots = completedSlots(in: today) + expiredMovedSlots(in: today, at: date)

        guard let previousDate = calendar.date(byAdding: .day, value: -1, to: date) else { return slots }
        let previous = await todayOverviewUseCase.compute(today: previousDate)
        slots += completedSlots(in: previous) + expiredMovedSlots(in: previous, at: date)
        return slots
    }

    /// Planned times of the moved after-meal slots of `overview` whose moved time has passed by `date`.
    /// A moved reminder that has already fired is no longer pending, so nothing else tells the
    /// scheduler that it replaced the one at the planned time.
    private func expiredMovedSlots(in overview: TodayOverview, at date: Date) -> [ScheduledReminder] {
        // A fallback overview carries no after-meal adjustments.
        guard !overview.isFallback else { return [] }

        return overview.glucoseSlots
            .filter { !$0.completed && $0.date <= date && abs($0.date.timeIntervalSince($0.plannedDate)) >= 60 }
            .map { slot in
                let kind = ScheduledReminder.Kind.glucose(mealSlot: slot.mealSlot, measurementType: slot.measurementType)
                return ScheduledReminder(kind: kind, date: slot.plannedDate)
            }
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
            currentCycleIndex: settings.currentCycleIndex,
            referenceDate: DayBoundary(settings: settings, calendar: calendar).logicalDay(containing: now()),
            calendar: calendar
        )
        try await settingsRepository.save(settings)
    }

    private func log(_ error: Error, operation: String, policy: UserSurfacePolicy) {
        logger.error(
            "\(operation, privacy: .public) failed. user_surface=\(policy.rawValue, privacy: .public) error=\(String(describing: error), privacy: .public)"
        )
    }
}
