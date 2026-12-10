import SwiftUI
import UIKit

/// The app's one model: the store, the project list every screen needs, and sync.
///
/// Screens load what they show from the store and reload when `revision` changes, which it does
/// after every change made here and after every pull from the cloud. Changes go through `perform`,
/// which shows a failure as an alert.
@MainActor
final class AppState: ObservableObject {
    let store: ProjectStore
    @Published private(set) var projects: [Project] = []
    @Published private(set) var revision = 0
    @Published var errorMessage: String?
    @Published private(set) var sync: SyncSettings
    @Published private(set) var isSyncing = false

    private let transport = TursoTransport()
    private var lastAttempt = Date.distantPast
    private var isActive = true
    private var ticker: Task<Void, Never>?

    private static let pushDelay: TimeInterval = 4
    private static let pullEvery: TimeInterval = 30
    private static let retryAfterError: TimeInterval = 60

    init(store: ProjectStore) {
        self.store = store
        sync = (try? store.syncSettings())
            ?? SyncSettings(url: "", token: "", lastSyncAt: nil, lastError: "", pending: 0)
        projects = (try? store.projects(includeArchived: false)) ?? []
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    func project(_ id: String) -> Project? {
        projects.first { $0.id == id }
    }

    /// Runs a change to the store. On success every screen reloads; on failure an alert says why.
    @discardableResult
    func perform<T>(_ change: () throws -> T) -> T? {
        do {
            let value = try change()
            didChange()
            return value
        } catch {
            errorMessage = error.userMessage
            return nil
        }
    }

    /// Reads from the store; a failure gives `nil` and an alert.
    func read<T>(_ query: () throws -> T) -> T? {
        do {
            return try query()
        } catch {
            errorMessage = error.userMessage
            return nil
        }
    }

    private func didChange() {
        projects = (try? store.projects(includeArchived: false)) ?? projects
        revision &+= 1
        refreshSync()
    }

    // MARK: Sync

    /// Saves the database and token from Settings and syncs at once. An empty URL turns sync off.
    func saveSync(url: String, token: String) {
        do {
            sync = try store.setSyncSettings(url: url, token: token)
            if sync.isOn { syncNow() }
        } catch {
            errorMessage = error.userMessage
        }
    }

    func syncNow(then completion: (() -> Void)? = nil) {
        guard !isSyncing, sync.isOn else {
            completion?()
            return
        }
        isSyncing = true
        lastAttempt = Date()
        let store = self.store
        let transport = self.transport
        Task {
            let pulled = await Task.detached(priority: .utility) { () -> UInt32 in
                (try? store.sync(transport: transport))?.pulled ?? 0
            }.value
            self.isSyncing = false
            self.refreshSync()
            if pulled > 0 {
                self.projects = (try? store.projects(includeArchived: false)) ?? self.projects
                self.revision &+= 1
            }
            completion?()
        }
    }

    /// For pull to refresh: returns when the sync has finished.
    func syncAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            syncNow { continuation.resume() }
        }
    }

    /// The app came to the front (sync now) or left it (push what's waiting before iOS suspends it).
    func sceneChanged(active: Bool) {
        isActive = active
        if active {
            syncNow()
        } else if sync.isOn, !isSyncing {
            let background = BackgroundTime()
            background.begin()
            syncNow { background.end() }
        }
    }

    private func refreshSync() {
        if let latest = try? store.syncSettings(), latest != sync { sync = latest }
    }

    /// Every two seconds while the app is in front: push a few seconds after a change, look for
    /// changes from other devices twice a minute, and wait a minute after a failure.
    private func tick() {
        guard isActive, !isSyncing else { return }
        refreshSync()
        guard sync.isOn else { return }
        let waited = Date().timeIntervalSince(lastAttempt)
        let due: TimeInterval
        if !sync.lastError.isEmpty {
            due = Self.retryAfterError
        } else if sync.pending > 0 {
            due = Self.pushDelay
        } else {
            due = Self.pullEvery
        }
        if waited >= due { syncNow() }
    }
}

/// A little time from iOS to finish a sync after the app leaves the screen.
@MainActor
private final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "OpenBoard sync") { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

/// Everything a project's screens show, loaded in one go.
struct ProjectData: Equatable {
    var lanes: [Lane] = []
    var tasks: [TaskItem] = []
    var labels: [TaskLabel] = []
    var modules: [Module] = []
    var pins: [Pin] = []

    @MainActor
    static func load(_ projectID: String, from app: AppState) -> ProjectData {
        ProjectData(
            lanes: (try? app.store.lanes(projectId: projectID)) ?? [],
            tasks: (try? app.store.tasks(projectId: projectID)) ?? [],
            labels: (try? app.store.labels(projectId: projectID)) ?? [],
            modules: (try? app.store.modules(projectId: projectID)) ?? [],
            pins: (try? app.store.pins(projectId: projectID)) ?? []
        )
    }

    func tasks(in lane: Lane) -> [TaskItem] {
        tasks.filter { $0.laneId == lane.id }
    }

    func labels(of task: TaskItem) -> [TaskLabel] {
        labels.filter { task.labelIds.contains($0.id) }
    }

    func module(of task: TaskItem) -> Module? {
        guard let id = task.moduleId else { return nil }
        return modules.first { $0.id == id }
    }

    func isPinned(_ task: TaskItem) -> Bool {
        pins.contains { $0.kind == .task && $0.itemId == task.id }
    }

    func isPinned(_ module: Module) -> Bool {
        pins.contains { $0.kind == .module && $0.itemId == module.id }
    }

    /// Pinned work items and modules, in pin order.
    var pinnedTasks: [TaskItem] {
        pins.filter { $0.kind == .task }.compactMap { pin in tasks.first { $0.id == pin.itemId } }
    }

    var pinnedModules: [Module] {
        pins.filter { $0.kind == .module }.compactMap { pin in modules.first { $0.id == pin.itemId } }
    }

    func lane(_ id: String) -> Lane? {
        lanes.first { $0.id == id }
    }
}

/// Where a tap can lead.
enum Route: Hashable {
    case project(String)
    case task(projectID: String, taskID: String)
    case module(projectID: String, moduleID: String)
    case label(projectID: String, labelID: String)
    case archivedTasks(projectID: String)
    case archivedProjects
}
