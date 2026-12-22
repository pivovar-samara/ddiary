//
//  DDiaryApp.swift
//  DDiary
//
//  Created by Ilia Khokhlov on 24.11.25.
//

import SwiftUI
import SwiftData
import UserNotifications
import OSLog

private enum PersistenceConstants {
    static let cloudKitContainerIdentifier = "iCloud.container.diary"
}

enum AppLaunchNotice: Equatable {
    case cloudSyncUnavailable

    var title: String {
        switch self {
        case .cloudSyncUnavailable:
            L10n.cloudSyncUnavailableTitle
        }
    }

    var message: String {
        switch self {
        case .cloudSyncUnavailable:
            L10n.cloudSyncUnavailableMessage
        }
    }
}

enum AppLaunchState {
    case ready(sharedModelContainer: ModelContainer, appContainer: AppContainer, launchNotice: AppLaunchNotice?)
    case failed(message: String)
}

@MainActor
struct AppBootstrapper {
    typealias ModelContainerFactory = (_ schema: Schema, _ migrationPlan: (any SchemaMigrationPlan.Type)?, _ configurations: [ModelConfiguration]) throws -> ModelContainer
    typealias AppContainerFactory = (_ modelContainer: ModelContainer) -> AppContainer

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "DDiary",
        category: "AppBootstrapper"
    )

    static func makeLaunchState(
        isUITesting: Bool,
        usesPrettyData: Bool = false,
        analyticsEnvironment: AnalyticsEnvironment = .current(),
        appContainerFactory: AppContainerFactory? = nil,
        prettyDataAppContainerFactory: AppContainerFactory = { modelContainer in
            AppContainer.prettyData(modelContainer: modelContainer)
        },
        modelContainerFactory: ModelContainerFactory = { schema, migrationPlan, configurations in
            try ModelContainer(for: schema, migrationPlan: migrationPlan, configurations: configurations)
        }
    ) -> AppLaunchState {
        // A default argument cannot reference another parameter, so the production factory
        // is resolved here instead. Analytics is opt-in: AppContainer now defaults to no-op.
        let resolvedAppContainerFactory: AppContainerFactory = appContainerFactory ?? { modelContainer in
            AppContainer(
                modelContext: ModelContext(modelContainer),
                analyticsRepository: AnalyticsRepositoryFactory.make(environment: analyticsEnvironment)
            )
        }
        let fullSchema = Schema(versionedSchema: DDiarySchemaV1.self)

        if isUITesting || usesPrettyData {
            do {
                return try makeReadyLaunchState(
                    fullSchema: fullSchema,
                    configuration: ModelConfiguration(
                        schema: fullSchema,
                        isStoredInMemoryOnly: true,
                        cloudKitDatabase: .none
                    ),
                    launchNotice: nil,
                    appContainerFactory: usesPrettyData ? prettyDataAppContainerFactory : resolvedAppContainerFactory,
                    seedPrettyData: usesPrettyData,
                    modelContainerFactory: modelContainerFactory
                )
            } catch {
                let message = L10n.startupStorageInitFailed(error.localizedDescription)
                return .failed(message: message)
            }
        }

        do {
            return try makeReadyLaunchState(
                fullSchema: fullSchema,
                configuration: ModelConfiguration(
                    schema: fullSchema,
                    cloudKitDatabase: .private(PersistenceConstants.cloudKitContainerIdentifier)
                ),
                launchNotice: nil,
                appContainerFactory: resolvedAppContainerFactory,
                modelContainerFactory: modelContainerFactory
            )
        } catch let cloudKitError {
            logger.error(
                "CloudKit-backed ModelContainer init failed. Falling back to local-only persistence. error=\(String(describing: cloudKitError), privacy: .public)"
            )

            do {
                return try makeReadyLaunchState(
                    fullSchema: fullSchema,
                    configuration: ModelConfiguration(
                        schema: fullSchema,
                        cloudKitDatabase: .none
                    ),
                    launchNotice: .cloudSyncUnavailable,
                    appContainerFactory: resolvedAppContainerFactory,
                    modelContainerFactory: modelContainerFactory
                )
            } catch let localError {
                logger.fault(
                    "Local-only fallback ModelContainer init failed after CloudKit init failure. cloud_error=\(String(describing: cloudKitError), privacy: .public) local_error=\(String(describing: localError), privacy: .public)"
                )

                let message = L10n.startupStorageInitFailed(localError.localizedDescription)
                return .failed(message: message)
            }
        }
    }

    private static func makeReadyLaunchState(
        fullSchema: Schema,
        configuration: ModelConfiguration,
        launchNotice: AppLaunchNotice?,
        appContainerFactory: AppContainerFactory,
        seedPrettyData: Bool = false,
        modelContainerFactory: ModelContainerFactory
    ) throws -> AppLaunchState {
        let sharedModelContainer = try modelContainerFactory(fullSchema, DDiaryMigrationPlan.self, [configuration])
        if seedPrettyData {
            try PrettyDataSeeder.seed(.showcase, into: sharedModelContainer)
        }
        let appContainer = appContainerFactory(sharedModelContainer)
        return .ready(
            sharedModelContainer: sharedModelContainer,
            appContainer: appContainer,
            launchNotice: launchNotice
        )
    }
}

@main
struct DDiaryApp: App {
    private let launchState: AppLaunchState
    private let notificationsCoordinator: NotificationsCoordinator?
    private let isUITesting: Bool
    private let usesPrettyData: Bool
    private let analyticsEnvironment: AnalyticsEnvironment

    init() {
        let analyticsEnvironment = AnalyticsEnvironment.make(
            arguments: ProcessInfo.processInfo.arguments,
            environment: ProcessInfo.processInfo.environment
        )
        self.isUITesting = analyticsEnvironment.isUITesting
        self.usesPrettyData = analyticsEnvironment.isPrettyData
        self.analyticsEnvironment = analyticsEnvironment

        // Before makeLaunchState: Crashlytics installs its signal and exception handlers inside
        // FirebaseApp.configure(), and the SwiftData + CloudKit init that follows is the most
        // crash-prone stretch of launch — it already needs a two-level fallback.
        FirebaseBootstrap.configureIfNeeded(environment: analyticsEnvironment)

        #if DEBUG
        // Must finish before the real CloudKit-backed container starts mirroring. Test runs inherit
        // the scheme's launch arguments, so they must never reach CloudKit through this path.
        if !analyticsEnvironment.isUnitTesting && !analyticsEnvironment.isUITesting {
            CloudKitSchemaInitializer.runIfRequested(
                containerIdentifier: PersistenceConstants.cloudKitContainerIdentifier
            )
        }
        #endif

        self.launchState = AppBootstrapper.makeLaunchState(
            isUITesting: analyticsEnvironment.isUITesting,
            usesPrettyData: analyticsEnvironment.isPrettyData,
            analyticsEnvironment: analyticsEnvironment
        )

        switch launchState {
        case let .ready(_, appContainer, launchNotice):
            if launchNotice == .cloudSyncUnavailable {
                // No CloudKit container was built, so no mirroring event will ever arrive.
                // Seed the monitor so Today and Settings report this like any other failure.
                appContainer.cloudSyncStatusMonitor.markUnavailable()
            }
            if usesPrettyData {
                self.notificationsCoordinator = nil
            } else {
                UserNotificationsRepository.registerCategories()
                let center = UNUserNotificationCenter.current()
                let coordinator = NotificationsCoordinator(container: appContainer)
                center.delegate = coordinator
                self.notificationsCoordinator = coordinator
            }
            Task { @MainActor in
                await appContainer.analyticsRepository.logAppOpen()
            }
        case .failed:
            self.notificationsCoordinator = nil
        }
    }

    var body: some Scene {
        WindowGroup {
            switch launchState {
            case let .ready(sharedModelContainer, appContainer, _):
                RootView()
                    .modifier(
                        GoogleSyncOnActivation(
                            // Test and screenshot runs must never reach the network.
                            isEnabled: !isUITesting && !usesPrettyData && !analyticsEnvironment.isUnitTesting,
                            syncUseCase: appContainer.syncWithGoogleUseCase
                        )
                    )
                    .appContainer(appContainer)
                    .modelContainer(sharedModelContainer)
            case .failed(let message):
                StartupErrorView(message: message)
            }
        }
    }
}

/// Sends records left unsent by an earlier run when the app is launched or returns to the foreground.
private struct GoogleSyncOnActivation: ViewModifier {
    let isEnabled: Bool
    let syncUseCase: SyncWithGoogleUseCase

    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content.onChange(of: scenePhase, initial: true) { _, phase in
            guard isEnabled, phase == .active else { return }
            syncUseCase.scheduleSyncIfConnected()
        }
    }
}

private struct StartupErrorView: View {
    let message: String

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(L10n.startupTitle)
                .font(.title3)
                .fontWeight(.semibold)
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(L10n.startupRecoveryHint)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(24)
        .accessibilityIdentifier("startup.error")
    }
}
