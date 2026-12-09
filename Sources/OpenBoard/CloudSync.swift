import Foundation
import Observation
import OpenBoardCore

/// Keeps this Mac's data and the Turso database the same: pushes a change a few seconds after it is
/// made, and looks for changes from other devices twice a minute. The rules live in the core
/// (`core/src/sync.rs`); this decides when to run them and reloads the window after a pull.
@Observable
final class CloudSync {
    private(set) static var current: CloudSync?

    private let model: AppModel
    @ObservationIgnored private let transport = TursoTransport()
    private(set) var settings: SyncSettings
    private(set) var isSyncing = false
    @ObservationIgnored private var lastAttempt = Date.distantPast
    @ObservationIgnored private var reloadWaiting = false

    private static let pushDelay: TimeInterval = 4
    private static let pullEvery: TimeInterval = 30
    private static let retryAfterError: TimeInterval = 60

    static func start(model: AppModel) {
        let sync = CloudSync(model: model)
        current = sync
        sync.watch()
    }

    private init(model: AppModel) {
        self.model = model
        settings = (try? model.store.syncSettings())
            ?? SyncSettings(url: "", token: "", lastSyncAt: nil, lastError: "", pending: 0)
    }

    var status: String { settings.status(isSyncing: isSyncing) }

    /// Saves the database and token from Settings and syncs at once. An empty URL turns sync off.
    func save(url: String, token: String) {
        do {
            settings = try model.store.setSyncSettings(url: url, token: token)
            if settings.isOn { syncNow() }
        } catch {
            model.errorMessage = error.userMessage
        }
    }

    func syncNow() {
        guard !isSyncing, settings.isOn else { return }
        isSyncing = true
        lastAttempt = .now
        let store = model.store
        let transport = transport
        Task {
            let pulled = await Task.detached { (try? store.sync(transport: transport))?.pulled ?? 0 }.value
            isSyncing = false
            refresh()
            if pulled > 0 { reloadWaiting = true }
            reloadIfIdle()
        }
    }

    private func refresh() {
        if let latest = try? model.store.syncSettings(), latest != settings { settings = latest }
    }

    /// Reloads after a pull, but not under a card being dragged or a title being typed.
    private func reloadIfIdle() {
        guard reloadWaiting, model.dragging == nil, model.renamingTaskID == nil, model.projectDraft == nil else { return }
        reloadWaiting = false
        model.reload()
    }

    private func watch() {
        Task { [weak self] in
            while !Task.isCancelled {
                self?.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func tick() {
        reloadIfIdle()
        guard !isSyncing else { return }
        refresh()
        guard settings.isOn else { return }
        let waited = Date.now.timeIntervalSince(lastAttempt)
        let due: TimeInterval = if !settings.lastError.isEmpty {
            Self.retryAfterError
        } else if settings.pending > 0 {
            Self.pushDelay
        } else {
            Self.pullEvery
        }
        if waited >= due { syncNow() }
    }
}
