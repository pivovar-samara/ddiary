import Foundation

// MARK: - MeasurementsRepository

/// MainActor-bound repository for creating, updating, deleting, and querying measurements.
/// Operates on SwiftData `@Model` types and must be used on the main actor.
@MainActor
public protocol MeasurementsRepository {
    // MARK: Blood Pressure (BP)

    /// Insert a new BP measurement.
    func insertBP(_ measurement: BPMeasurement) async throws

    /// Update an existing BP measurement.
    func updateBP(_ measurement: BPMeasurement) async throws

    /// Delete a BP measurement.
    func deleteBP(_ measurement: BPMeasurement) async throws

    /// Fetch a BP measurement by identifier.
    func bpMeasurement(id: UUID) async throws -> BPMeasurement?

    /// Fetch BP measurements within a date range [from, to].
    func bpMeasurements(from: Date, to: Date) async throws -> [BPMeasurement]

    /// Fetch BP measurements with pending or failed Google sync status.
    func pendingOrFailedBPSync() async throws -> [BPMeasurement]

    // MARK: Glucose

    /// Insert a new Glucose measurement.
    func insertGlucose(_ measurement: GlucoseMeasurement) async throws

    /// Update an existing Glucose measurement.
    func updateGlucose(_ measurement: GlucoseMeasurement) async throws

    /// Delete a Glucose measurement.
    func deleteGlucose(_ measurement: GlucoseMeasurement) async throws

    /// Fetch a Glucose measurement by identifier.
    func glucoseMeasurement(id: UUID) async throws -> GlucoseMeasurement?

    /// Fetch Glucose measurements within a date range [from, to].
    func glucoseMeasurements(from: Date, to: Date) async throws -> [GlucoseMeasurement]

    /// Fetch Glucose measurements with pending or failed Google sync status.
    func pendingOrFailedGlucoseSync() async throws -> [GlucoseMeasurement]

    // MARK: Google sync

    /// Mark every BP and Glucose measurement with `.success` status as `.pending`, so that the whole
    /// history is sent again. Saves once; on failure no status is changed.
    func resetSyncedMeasurementsToPending() async throws
}

// MARK: - SettingsRepository

/// MainActor-bound repository for accessing and persisting `UserSettings`.
@MainActor
public protocol SettingsRepository {
    /// Returns the existing `UserSettings` or creates a default one if absent.
    func getOrCreate() async throws -> UserSettings

    /// Persist changes to `UserSettings`.
    func save(_ settings: UserSettings) async throws

    /// Explicitly trigger an update/save cycle for `UserSettings`.
    /// Implementations may treat this the same as `save`.
    func update(_ settings: UserSettings) async throws
}

// MARK: - GoogleIntegrationRepository

/// MainActor-bound repository for accessing and updating Google Sheets integration state.
@MainActor
public protocol GoogleIntegrationRepository {
    /// Returns the existing `GoogleIntegration` or creates one if absent.
    func getOrCreate() async throws -> GoogleIntegration

    /// Persist changes to `GoogleIntegration`.
    func save(_ integration: GoogleIntegration) async throws

    /// Update an existing `GoogleIntegration`.
    func update(_ integration: GoogleIntegration) async throws

    /// Clear tokens and disable integration on logout.
    func clearTokens(_ integration: GoogleIntegration) async throws

    /// Read the stored Google OAuth refresh token from the Keychain.
    func getRefreshToken() async throws -> String?

    /// Write or delete the Google OAuth refresh token in the Keychain.
    /// Passing `nil` deletes any stored token.
    func setRefreshToken(_ token: String?) async throws
}

// MARK: - NotificationsRepository

public struct ScheduledReminder: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case bloodPressure
        case glucose(mealSlot: MealSlot, measurementType: GlucoseMeasurementType)
    }

    public let kind: Kind
    public let date: Date

    public init(kind: Kind, date: Date) {
        self.kind = kind
        self.date = date
    }
}

/// Blood pressure reminder schedule, as a value type so it can cross actors.
public struct BloodPressureSchedule: Sendable, Equatable {
    public let times: [Int]
    public let activeWeekdays: Set<Int>
    /// Minutes past midnight at which the logical day begins (see `DayBoundary`).
    public let dayRolloverMinutes: Int

    public init(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) {
        self.times = times
        self.activeWeekdays = activeWeekdays
        self.dayRolloverMinutes = dayRolloverMinutes
    }
}

/// Glucose reminder schedule, as a value type so it can cross actors.
public enum GlucoseSchedule: Sendable, Equatable {
    /// Fixed daily slots. `bedtimeTime == nil` disables the bedtime reminder.
    case daily(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        enableBeforeMeal: Bool,
        enableAfterMeal2h: Bool,
        bedtimeTime: DateComponents?,
        dayRolloverMinutes: Int
    )
    /// The 4-day cycle, planned for at most `numberOfDays` logical days from the current one.
    case cycle(configuration: GlucoseCycleConfiguration, numberOfDays: Int, dayRolloverMinutes: Int)
}

/// Sendable infrastructure repository for scheduling and managing local notifications.
/// Operates purely on value types/DTOs and does not depend on SwiftData models.
public protocol NotificationsRepository: Sendable {
    /// Request authorization for notifications. Returns the current authorization state.
    func requestAuthorization() async throws -> Bool

    /// Returns `true` when there are pending user-triggered one-off requests that should be preserved.
    /// Used to avoid destructive startup rescheduling that would remove snoozed/shifted reminders.
    func hasPendingNotificationRequests() async -> Bool

    // The scheduling methods take `dayRolloverMinutes`: reminders are planned per logical day (see
    // `DayBoundary`), the same way the Today screen places its slots.

    // MARK: Blood Pressure scheduling

    /// Schedule repeating notifications for blood pressure times.
    /// - Parameters:
    ///   - times: Minutes since midnight for each desired reminder time (e.g., 9:00 -> 540).
    ///   - activeWeekdays: Weekday indices (1...7) of the logical days to schedule on.
    func scheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws

    /// Cancel all scheduled BP notifications.
    func cancelBloodPressure() async

    /// Reschedule BP notifications by cancelling existing ones and scheduling the provided set.
    func rescheduleBloodPressure(times: [Int], activeWeekdays: Set<Int>, dayRolloverMinutes: Int) async throws

    // MARK: Glucose scheduling

    /// Schedule before-meal glucose notifications for breakfast, lunch, and dinner.
    func scheduleGlucoseBeforeMeal(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws

    /// Schedule after-meal (2h) glucose notifications for breakfast, lunch, and dinner.
    func scheduleGlucoseAfterMeal2h(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        isEnabled: Bool,
        dayRolloverMinutes: Int
    ) async throws

    /// Schedule bedtime glucose notification.
    func scheduleGlucoseBedtime(isEnabled: Bool, time: DateComponents?, dayRolloverMinutes: Int) async throws

    /// Cancel all scheduled glucose notifications (before, after, bedtime).
    func cancelGlucose() async

    /// Reschedule glucose notifications by cancelling existing ones and scheduling the provided set.
    /// - Note: Bedtime reminders are disabled by passing `nil` for `bedtimeTime`.
    ///         Passing a non-`nil` value enables bedtime reminders at the specified time.
    func rescheduleGlucose(
        breakfast: DateComponents,
        lunch: DateComponents,
        dinner: DateComponents,
        enableBeforeMeal: Bool,
        enableAfterMeal2h: Bool,
        bedtimeTime: DateComponents?,
        dayRolloverMinutes: Int
    ) async throws

    /// Reschedule glucose notifications in a fixed 4-day cycle:
    /// breakfast+2h, lunch+2h, dinner+2h, bedtime, then repeat.
    func rescheduleGlucoseCycle(
        configuration: GlucoseCycleConfiguration,
        startDate: Date,
        numberOfDays: Int,
        dayRolloverMinutes: Int
    ) async throws

    // MARK: Joint scheduling

    /// Replaces all planned BP and glucose reminders (snoozed and shifted one-offs are kept) and shares
    /// the system's pending-request limit between the two kinds: the nearest reminders of both kinds
    /// are scheduled, so neither one crowds the other out. `nil` leaves that kind unscheduled.
    /// - Parameter completedSlots: slots that already have a value; no reminder is planned for them.
    func rescheduleReminders(
        bloodPressure: BloodPressureSchedule?,
        glucose: GlucoseSchedule?,
        skipping completedSlots: [ScheduledReminder]
    ) async throws

    // MARK: One-off helpers for actions (snooze/cancel by id)
    /// Schedule a one-off notification at a specific date (non-repeating).
    func scheduleOneOff(
        at date: Date,
        identifier: String,
        title: String,
        body: String,
        categoryIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) async

    /// Convenience for snoozing: schedule a one-off notification after N minutes.
    func snooze(
        originalIdentifier: String,
        minutes: Int,
        title: String,
        body: String,
        categoryIdentifier: String,
        mealSlotRawValue: String?,
        measurementTypeRawValue: String?
    ) async

    /// Cancel a specific notification by identifier (pending and delivered).
    func cancel(withIdentifier id: String) async

    /// Mark a planned BP slot as completed by removing matching pending and delivered notifications,
    /// including snoozed copies of the slot's reminder.
    func cancelPlannedBloodPressureNotification(at scheduledDate: Date) async

    /// Mark a planned glucose slot as completed.
    /// Removes matching one-off/repeating pending and delivered reminders, their snoozed copies,
    /// and, for after-meal slots, the shifted one-off scheduled for that meal and time.
    func cancelPlannedGlucoseNotification(
        measurementType: GlucoseMeasurementType,
        mealSlot: MealSlot,
        at scheduledDate: Date
    ) async

    /// Returns reminders that are currently pending or delivered for the specified calendar day.
    /// Used by Today screen computation to stay aligned with real notification state.
    func scheduledReminders(on day: Date) async -> [ScheduledReminder]

    /// Cancel all scheduled notifications (BP and Glucose).
    func cancelAll() async

    /// Cancel all scheduled notifications except user-triggered one-offs (snooze/shifted).
    /// Preserves pending requests whose identifiers contain `.snooze.` or `.shifted.`.
    /// Delivered notifications are left untouched; see `removeDeliveredNotifications(notMatching:)`.
    func cancelAllExceptOneOffRequests() async

    /// Removes every delivered BP/glucose reminder that does not belong to one of `openSlots`
    /// (the Today screen's slots still without a value), including their snoozed copies.
    /// This drops reminders of past logical days, logged slots, and slots that settings removed.
    func removeDeliveredNotifications(notMatching openSlots: [ScheduledReminder]) async

    // MARK: Badge management

    /// Set the app icon badge to the given count. Pass 0 to clear the badge.
    func setBadgeCount(_ count: Int) async
}

// MARK: - Badge management defaults (nonisolated)
/// Default no-op badge implementation. Intentionally *not* in the @MainActor extension
/// so conforming types do not inherit main-actor isolation on their matching witness.
public extension NotificationsRepository {
    func setBadgeCount(_ count: Int) async {}

    func removeDeliveredNotifications(notMatching _: [ScheduledReminder]) async {}

    /// Default: schedules the two kinds independently, one after another. Implementations that own the
    /// pending-request limit (e.g. `UserNotificationsRepository`) override this to share it.
    func rescheduleReminders(
        bloodPressure: BloodPressureSchedule?,
        glucose: GlucoseSchedule?,
        skipping _: [ScheduledReminder]
    ) async throws {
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

    /// Reschedules glucose reminders using whichever granular API matches `schedule`.
    func rescheduleGlucose(_ schedule: GlucoseSchedule, startingAt startDate: Date) async throws {
        switch schedule {
        case let .daily(breakfast, lunch, dinner, enableBeforeMeal, enableAfterMeal2h, bedtimeTime, dayRolloverMinutes):
            try await rescheduleGlucose(
                breakfast: breakfast,
                lunch: lunch,
                dinner: dinner,
                enableBeforeMeal: enableBeforeMeal,
                enableAfterMeal2h: enableAfterMeal2h,
                bedtimeTime: bedtimeTime,
                dayRolloverMinutes: dayRolloverMinutes
            )
        case let .cycle(configuration, numberOfDays, dayRolloverMinutes):
            try await rescheduleGlucoseCycle(
                configuration: configuration,
                startDate: startDate,
                numberOfDays: numberOfDays,
                dayRolloverMinutes: dayRolloverMinutes
            )
        }
    }
}

// MARK: - Convenience APIs from UserSettings (MainActor-only)
@MainActor
public extension NotificationsRepository {
    /// Convenience: Reschedule all BP notifications using the provided settings model.
    /// Extracts only value data from `UserSettings` on the main actor and forwards
    /// to the granular scheduling API to avoid sending `@Model` instances across actors.
    func scheduleBPNotifications(settings: UserSettings) async throws {
        let schedule = bloodPressureSchedule(from: settings)
        try await rescheduleBloodPressure(
            times: schedule.times,
            activeWeekdays: schedule.activeWeekdays,
            dayRolloverMinutes: schedule.dayRolloverMinutes
        )
    }

    /// Convenience: Reschedule all Glucose notifications using the provided settings model.
    /// Uses meal times and feature toggles from `UserSettings`.
    func scheduleGlucoseNotifications(settings: UserSettings) async throws {
        try await rescheduleGlucose(glucoseSchedule(from: settings), startingAt: Date())
    }

    /// Blood pressure schedule described by `settings`.
    func bloodPressureSchedule(from settings: UserSettings) -> BloodPressureSchedule {
        BloodPressureSchedule(
            times: settings.bpTimes,
            activeWeekdays: settings.bpActiveWeekdays,
            dayRolloverMinutes: settings.dayRolloverMinutes
        )
    }

    /// Glucose schedule described by `settings`: the 4-day cycle (28 days ahead) or the daily slots.
    func glucoseSchedule(from settings: UserSettings) -> GlucoseSchedule {
        let breakfast = DateComponents(hour: settings.breakfastHour, minute: settings.breakfastMinute)
        let lunch = DateComponents(hour: settings.lunchHour, minute: settings.lunchMinute)
        let dinner = DateComponents(hour: settings.dinnerHour, minute: settings.dinnerMinute)
        let bedtime = DateComponents(hour: settings.bedtimeHour, minute: settings.bedtimeMinute)

        if settings.enableDailyCycleMode {
            let anchorDate = settings.dailyCycleAnchorDate
                ?? GlucoseCyclePlanner.fallbackAnchorDate(
                    currentCycleIndex: settings.currentCycleIndex,
                    referenceDate: DayBoundary(settings: settings).logicalDay(containing: Date())
                )
            let configuration = GlucoseCycleConfiguration(
                anchorDate: anchorDate,
                breakfast: breakfast,
                lunch: lunch,
                dinner: dinner,
                bedtime: bedtime,
                overrides: settings.cycleOverrides
            )
            return .cycle(
                configuration: configuration,
                numberOfDays: 28,
                dayRolloverMinutes: settings.dayRolloverMinutes
            )
        }
        // Use the user-configured bedtime time when the slot is enabled.
        return .daily(
            breakfast: breakfast,
            lunch: lunch,
            dinner: dinner,
            enableBeforeMeal: settings.enableBeforeMeal,
            enableAfterMeal2h: settings.enableAfterMeal2h,
            bedtimeTime: settings.bedtimeSlotEnabled ? bedtime : nil,
            dayRolloverMinutes: settings.dayRolloverMinutes
        )
    }

    /// Convenience: Cancel all pending notifications (BP and Glucose).
    func cancelAllNotifications() async {
        await cancelAll()
    }

    /// Default implementation: simply calls `cancelAll()` and therefore does **not**
    /// preserve any existing notification requests (including snoozed, shifted, or one-off).
    /// Preservation of such requests is only guaranteed for concrete types
    /// (e.g. `UserNotificationsRepository`) that override this method with a custom behavior.
    func cancelAllExceptOneOffRequests() async {
        await cancelAll()
    }


    /// When a before-meal measurement is logged off schedule, shift today's paired
    /// after-meal (2h) reminder from the original planned time to the new +2h time.
    func rescheduleShiftedAfterMeal2hNotification(
        mealSlot: MealSlot,
        originalAfterDate: Date,
        shiftedAfterDate: Date
    ) async {
        guard mealSlot != .none else { return }
        guard shiftedAfterDate > Date() else { return }
        guard abs(shiftedAfterDate.timeIntervalSince(originalAfterDate)) >= 60 else { return }

        await cancelPlannedGlucoseNotification(measurementType: .afterMeal2h, mealSlot: mealSlot, at: originalAfterDate)

        let payload: (title: String, body: String)
        switch mealSlot {
        case .breakfast:
            payload = (L10n.notificationGlucoseAfterBreakfast2hTitle, L10n.notificationGlucoseAfterBreakfast2hBody)
        case .lunch:
            payload = (L10n.notificationGlucoseAfterLunch2hTitle, L10n.notificationGlucoseAfterLunch2hBody)
        case .dinner:
            payload = (L10n.notificationGlucoseAfterDinner2hTitle, L10n.notificationGlucoseAfterDinner2hBody)
        case .none:
            return
        }

        let calendar = Calendar.current
        let identifier = shiftedAfterMealIdentifier(mealSlot: mealSlot, date: shiftedAfterDate, calendar: calendar)
        await cancel(withIdentifier: identifier)
        await scheduleOneOff(
            at: shiftedAfterDate,
            identifier: identifier,
            title: payload.title,
            body: payload.body,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseAfterCategory,
            userInfo: [
                "mealSlot": mealSlot.rawValue,
                "measurementType": GlucoseMeasurementType.afterMeal2h.rawValue,
            ]
        )
    }

    /// Convenience: Cancel everything and schedule both BP and Glucose from settings.
    /// Preserves pending user-triggered one-offs (snooze/shifted) across the reschedule.
    /// BP and glucose share the pending-request limit: the nearest reminders of both kinds are kept.
    /// Slots in `completedSlots` already have a value and get no reminder.
    /// Call this after saving settings or after first authorization is granted.
    func scheduleAllNotifications(
        settings: UserSettings,
        skipping completedSlots: [ScheduledReminder] = []
    ) async throws {
        await cancelAllExceptOneOffRequests()
        try await rescheduleReminders(
            bloodPressure: bloodPressureSchedule(from: settings),
            glucose: glucoseSchedule(from: settings),
            skipping: completedSlots
        )
    }

    /// Schedules a debug-only BP notification that matches production category/content.
    func scheduleDebugBloodPressureNotification(after seconds: TimeInterval = 10) async {
        let date = Date().addingTimeInterval(seconds)
        let identifier = "ddiary.debug.bp.\(Int(date.timeIntervalSince1970))"
        await scheduleOneOff(
            at: date,
            identifier: identifier,
            title: L10n.notificationBPTitle,
            body: L10n.notificationBPBody,
            categoryIdentifier: UserNotificationsRepository.IDs.bpCategory,
            userInfo: [:]
        )
    }

    /// Schedules a debug-only Glucose notification that matches production category/content.
    func scheduleDebugGlucoseNotification(after seconds: TimeInterval = 10) async {
        let date = Date().addingTimeInterval(seconds)
        let identifier = "ddiary.debug.glucose.before.breakfast.\(Int(date.timeIntervalSince1970))"
        await scheduleOneOff(
            at: date,
            identifier: identifier,
            title: L10n.notificationGlucoseBeforeBreakfastTitle,
            body: L10n.notificationGlucoseBeforeBreakfastBody,
            categoryIdentifier: UserNotificationsRepository.IDs.glucoseBeforeCategory,
            userInfo: [
                "mealSlot": MealSlot.breakfast.rawValue,
                "measurementType": GlucoseMeasurementType.beforeMeal.rawValue,
            ]
        )
    }

    private func shiftedAfterMealIdentifier(mealSlot: MealSlot, date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = parts.year ?? 0
        let month = parts.month ?? 0
        let day = parts.day ?? 0
        let hour = parts.hour ?? 0
        let minute = parts.minute ?? 0
        return "\(UserNotificationsRepository.IDs.glucoseAfterPrefix)shifted.\(mealSlot.rawValue).d\(String(format: "%04d", year))\(String(format: "%02d", month))\(String(format: "%02d", day)).\(String(format: "%02d", hour))\(String(format: "%02d", minute))"
    }
}

// MARK: - AnalyticsRepository

/// Sendable infrastructure repository for analytics logging.
public protocol AnalyticsRepository: Sendable {
    /// App launched/opened event.
    func logAppOpen() async

    /// A measurement was logged by the user.
    func logMeasurementLogged(kind: AnalyticsMeasurementKind) async

    /// A measurement save attempt failed.
    func logMeasurementSaveFailed(kind: AnalyticsMeasurementKind, reason: String?) async

    /// Schedule settings were updated.
    func logScheduleUpdated(kind: AnalyticsScheduleKind) async

    /// Schedule update failed.
    func logScheduleUpdateFailed(kind: AnalyticsScheduleKind, reason: String?) async

    /// CSV export occurred.
    func logExportCSV() async

    /// Google Sheets sync success.
    func logGoogleSyncSuccess() async

    /// Google Sheets sync failure with an optional reason.
    func logGoogleSyncFailure(reason: String?) async

    /// Google Sheets sync finished summary.
    func logGoogleSyncFinished(successCount: Int, failureCount: Int) async

    /// Google Sheets integration enabled.
    func logGoogleEnabled() async

    /// Google Sheets integration disabled.
    func logGoogleDisabled() async
}

// MARK: - Analytics helper enums

public enum AnalyticsMeasurementKind: Sendable {
    case bloodPressure
    case glucose
}

public enum AnalyticsScheduleKind: Sendable {
    case bloodPressure
    case glucose
}

// MARK: - GoogleSheetsClient

public struct GoogleSheetsCredentials: Sendable {
    public let spreadsheetId: String
    public let refreshToken: String
    public let googleUserId: String?

    public init(spreadsheetId: String, refreshToken: String, googleUserId: String?) {
        self.spreadsheetId = spreadsheetId
        self.refreshToken = refreshToken
        self.googleUserId = googleUserId
    }
}

public struct GoogleSheetsBPRow: Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let systolic: Int
    public let diastolic: Int
    public let pulse: Int
    public let comment: String?

    public init(
        id: UUID,
        timestamp: Date,
        systolic: Int,
        diastolic: Int,
        pulse: Int,
        comment: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.systolic = systolic
        self.diastolic = diastolic
        self.pulse = pulse
        self.comment = comment
    }
}

public struct GoogleSheetsGlucoseRow: Sendable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let value: Double
    public let unit: GlucoseUnit
    public let measurementType: GlucoseMeasurementType
    public let mealSlot: MealSlot
    public let comment: String?

    public init(
        id: UUID,
        timestamp: Date,
        value: Double,
        unit: GlucoseUnit,
        measurementType: GlucoseMeasurementType,
        mealSlot: MealSlot,
        comment: String?
    ) {
        self.id = id
        self.timestamp = timestamp
        self.value = value
        self.unit = unit
        self.measurementType = measurementType
        self.mealSlot = mealSlot
        self.comment = comment
    }
}

public protocol GoogleSheetsClient: Sendable {
    func appendBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws
    func appendGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws
    /// Updates an existing row if the id is present, otherwise appends a new row.
    func upsertBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws
    /// Updates an existing row if the id is present, otherwise appends a new row.
    func upsertGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws
    /// Ensures spreadsheet sheets and header rows exist.
    func ensureSheetsAndHeaders(credentials: GoogleSheetsCredentials) async throws

    /// Returns an existing spreadsheet id for the provided title, or nil when none are found.
    /// Implementations should use the provided refresh token to obtain an access token.
    func findSpreadsheetIdByTitle(refreshToken: String, title: String) async throws -> String?

    /// Creates a new Google Spreadsheet with required sheets and header rows and returns its `spreadsheetId`.
    /// Implementations should use the provided refresh token to obtain an access token.
    func createSpreadsheetAndSetup(refreshToken: String, title: String) async throws -> String
}

public enum GoogleSheetsClientProtocolError: Error { case unimplemented }

public extension GoogleSheetsClient {
    func upsertBloodPressureRow(_ row: GoogleSheetsBPRow, credentials: GoogleSheetsCredentials) async throws {
        try await appendBloodPressureRow(row, credentials: credentials)
    }

    func upsertGlucoseRow(_ row: GoogleSheetsGlucoseRow, credentials: GoogleSheetsCredentials) async throws {
        try await appendGlucoseRow(row, credentials: credentials)
    }

    func ensureSheetsAndHeaders(credentials: GoogleSheetsCredentials) async throws {
        // Default no-op for non-live implementations.
    }

    func findSpreadsheetIdByTitle(refreshToken: String, title: String) async throws -> String? {
        nil
    }

    func createSpreadsheetAndSetup(refreshToken: String, title: String) async throws -> String {
        throw GoogleSheetsClientProtocolError.unimplemented
    }
}
