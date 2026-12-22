import Foundation
import SwiftData

@MainActor
final class SwiftDataMeasurementsRepository: MeasurementsRepository {
    private let context: ModelContext

    // MARK: - Initializers
    init(modelContainer: ModelContainer) {
        self.context = ModelContext(modelContainer)
    }

    init(modelContext: ModelContext) {
        self.context = modelContext
    }

    // MARK: - BP CRUD
    func insertBP(_ measurement: BPMeasurement) async throws {
        context.insert(measurement)
        try context.save()
        notifyMeasurementsDidChange()
    }

    func updateBP(_ measurement: BPMeasurement) async throws {
        // SwiftData tracks changes on managed instances automatically.
        try context.save()
        notifyMeasurementsDidChange()
    }

    func deleteBP(_ measurement: BPMeasurement) async throws {
        context.delete(measurement)
        try context.save()
        notifyMeasurementsDidChange()
    }

    func bpMeasurement(id: UUID) async throws -> BPMeasurement? {
        let descriptor = FetchDescriptor<BPMeasurement>(
            predicate: #Predicate { $0.id == id }
        )
        return try context.fetch(descriptor).first
    }

    func bpMeasurements(from: Date, to: Date) async throws -> [BPMeasurement] {
        let predicate = #Predicate<BPMeasurement> { m in
            m.timestamp >= from && m.timestamp <= to
        }
        let sort = [SortDescriptor(\BPMeasurement.timestamp, order: .forward)]
        let descriptor = FetchDescriptor<BPMeasurement>(predicate: predicate, sortBy: sort)
        return try context.fetch(descriptor)
    }

    func pendingOrFailedBPSync() async throws -> [BPMeasurement] {
        let sort = [SortDescriptor(\BPMeasurement.timestamp, order: .forward)]
        let descriptor = FetchDescriptor<BPMeasurement>(sortBy: sort)
        return try context.fetch(descriptor).filter { measurement in
            measurement.googleSyncStatus == .pending || measurement.googleSyncStatus == .failed
        }
    }

    // MARK: - Glucose CRUD
    func insertGlucose(_ measurement: GlucoseMeasurement) async throws {
        context.insert(measurement)
        try context.save()
        notifyMeasurementsDidChange()
    }

    func updateGlucose(_ measurement: GlucoseMeasurement) async throws {
        // SwiftData tracks changes on managed instances automatically.
        try context.save()
        notifyMeasurementsDidChange()
    }

    func deleteGlucose(_ measurement: GlucoseMeasurement) async throws {
        context.delete(measurement)
        try context.save()
        notifyMeasurementsDidChange()
    }

    func glucoseMeasurement(id: UUID) async throws -> GlucoseMeasurement? {
        let descriptor = FetchDescriptor<GlucoseMeasurement>(
            predicate: #Predicate { $0.id == id }
        )
        return try context.fetch(descriptor).first
    }

    func glucoseMeasurements(from: Date, to: Date) async throws -> [GlucoseMeasurement] {
        let predicate = #Predicate<GlucoseMeasurement> { m in
            m.timestamp >= from && m.timestamp <= to
        }
        let sort = [SortDescriptor(\GlucoseMeasurement.timestamp, order: .forward)]
        let descriptor = FetchDescriptor<GlucoseMeasurement>(predicate: predicate, sortBy: sort)
        return try context.fetch(descriptor)
    }

    func pendingOrFailedGlucoseSync() async throws -> [GlucoseMeasurement] {
        let sort = [SortDescriptor(\GlucoseMeasurement.timestamp, order: .forward)]
        let descriptor = FetchDescriptor<GlucoseMeasurement>(sortBy: sort)
        return try context.fetch(descriptor).filter { measurement in
            measurement.googleSyncStatus == .pending || measurement.googleSyncStatus == .failed
        }
    }

    // MARK: - Google sync
    func resetSyncedMeasurementsToPending() async throws {
        let bp = try context.fetch(FetchDescriptor<BPMeasurement>())
            .filter { $0.googleSyncStatus == .success }
        let glucose = try context.fetch(FetchDescriptor<GlucoseMeasurement>())
            .filter { $0.googleSyncStatus == .success }
        guard !bp.isEmpty || !glucose.isEmpty else { return }

        bp.forEach { $0.googleSyncStatus = .pending }
        glucose.forEach { $0.googleSyncStatus = .pending }
        do {
            try context.save()
        } catch {
            // The context is shared: a later unrelated save must not persist a reset reported as failed.
            bp.forEach { $0.googleSyncStatus = .success }
            glucose.forEach { $0.googleSyncStatus = .success }
            throw error
        }
        notifyMeasurementsDidChange()
    }

    private func notifyMeasurementsDidChange() {
        NotificationCenter.default.post(name: .measurementsDidChange, object: nil)
    }
}
