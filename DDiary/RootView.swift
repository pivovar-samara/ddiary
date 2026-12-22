//
//  RootView.swift
//  DDiary
//
//  Created by Ilia Khokhlov on 24.11.25.
//

import SwiftUI
import Combine

private enum RootTab: Hashable {
    case today
    case history
    case settings
#if DEBUG
    case debug
#endif
}

struct RootView: View {
    @Environment(\.appContainer) private var container: AppContainer
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedTab: RootTab = .today

    var body: some View {
        ZStack(alignment: .top) {
            TabView(selection: $selectedTab) {
                // Today
                NavigationStack {
                    TodayView(isActiveTab: selectedTab == .today)
                        .navigationTitle(L10n.screenTodayTitle)
                }
                .tag(RootTab.today)
                .tabItem {
                    Label(L10n.tabToday, systemImage: "calendar")
                        .accessibilityIdentifier("tab.today")
                }
                
                // History
                NavigationStack {
                    HistoryView().navigationTitle(L10n.screenHistoryTitle)
                }
                .tag(RootTab.history)
                .tabItem {
                    Label(L10n.tabHistory, systemImage: "clock")
                        .accessibilityIdentifier("tab.history")
                }
                
                // Settings
                NavigationStack {
                    SettingsView().navigationTitle(L10n.screenSettingsTitle)
                }
                .tag(RootTab.settings)
                .tabItem {
                    Label(L10n.tabSettings, systemImage: "gear")
                        .accessibilityIdentifier("tab.settings")
                }

#if DEBUG
                if !container.isPrettyDataMode {
                NavigationStack {
                    DebugView().navigationTitle(L10n.screenDebugTitle)
                }
                .tag(RootTab.debug)
                .tabItem {
                    Label(L10n.tabDebug, systemImage: "ladybug")
                        .accessibilityIdentifier("tab.debug")
                }
                }
#endif
            }
            .onAppear {
                routeToTodayIfPendingQuickEntry()
            }
            .onReceive(NotificationCenter.default.publisher(for: .notificationQuickEntryRequested)) { _ in
                routeToTodayIfPendingQuickEntry()
            }
            .task {
                await container.updateSchedulesUseCase.requestAuthorizationAndSchedule()
            }
            .onChange(of: scenePhase) { _, newPhase in
                guard newPhase == .active else { return }
                // Extends the schedule when a new calendar day began while the app was in the background.
                Task { await container.updateSchedulesUseCase.refreshSchedulesIfDayChanged() }
            }
        }
    }

    private func routeToTodayIfPendingQuickEntry() {
        guard NotificationQuickEntryRouter.shared.hasPendingRequest else { return }
        selectedTab = .today
    }
}

#Preview {
    NavigationStack {
        RootView()
    }
    .appContainer(.preview)
}
