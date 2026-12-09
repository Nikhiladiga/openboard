import SwiftUI

@main
struct OpenBoardMobileApp: App {
    @StateObject private var launch = Launch()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if let app = launch.app {
                    RootView().environmentObject(app)
                } else {
                    ContentUnavailableView(
                        "Can’t Open Your Data",
                        systemImage: "exclamationmark.triangle",
                        description: Text(launch.failure)
                    )
                }
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .active: launch.app?.sceneChanged(active: true)
                case .background: launch.app?.sceneChanged(active: false)
                default: break
                }
            }
        }
    }
}

/// Opens the store once, when the app starts. The data file is the same format as the Mac app's.
@MainActor
final class Launch: ObservableObject {
    let app: AppState?
    let failure: String

    init() {
        let path = URL.applicationSupportDirectory
            .appending(path: "OpenBoard", directoryHint: .isDirectory)
            .appending(path: "OpenBoard.sqlite")
            .path(percentEncoded: false)
        do {
            app = AppState(store: try ProjectStore.open(path: path))
            failure = ""
        } catch {
            app = nil
            failure = error.userMessage
        }
    }
}

struct RootView: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        TabView {
            NavigationStack {
                HomeScreen().withRoutes()
            }
            .tabItem { Label("Home", systemImage: "house") }

            NavigationStack {
                SearchScreen().withRoutes()
            }
            .tabItem { Label("Search", systemImage: "magnifyingglass") }

            NavigationStack {
                SettingsScreen().withRoutes()
            }
            .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .alert(
            "Something Went Wrong",
            isPresented: Binding(
                get: { app.errorMessage != nil },
                set: { showing in if !showing { app.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.errorMessage ?? "")
        }
    }
}

extension View {
    /// The screens a `Route` opens, for each tab's navigation stack.
    func withRoutes() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .project(let id):
                ProjectScreen(projectID: id)
            case .task(let projectID, let taskID):
                TaskDetailScreen(projectID: projectID, taskID: taskID)
            case .module(let projectID, let moduleID):
                FilteredTasksScreen(projectID: projectID, filter: .module(moduleID))
            case .label(let projectID, let labelID):
                FilteredTasksScreen(projectID: projectID, filter: .label(labelID))
            case .archivedTasks(let projectID):
                ArchivedTasksScreen(projectID: projectID)
            case .archivedProjects:
                ArchivedProjectsScreen()
            }
        }
    }
}
