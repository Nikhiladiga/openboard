import Foundation
#if canImport(OpenBoardCore)
import OpenBoardCore
#endif

// Shared by the Mac app and the iPhone app (ios/project.yml lists this file).

/// The HTTP client the core's sync uses to reach the Turso database. The core calls `post` on a
/// background thread and waits for the answer.
nonisolated final class TursoTransport: SyncTransport, @unchecked Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    func post(url: String, token: String, body: String) -> HttpReply {
        guard let target = URL(string: url) else {
            return HttpReply(status: 0, body: "", error: "The database URL isn't a URL.")
        }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)

        let box = ReplyBox()
        let done = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { data, response, error in
            if let error {
                box.reply = HttpReply(status: 0, body: "", error: error.localizedDescription)
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                box.reply = HttpReply(
                    status: UInt16(clamping: status),
                    body: String(decoding: data ?? Data(), as: UTF8.self),
                    error: ""
                )
            }
            done.signal()
        }
        task.resume()
        done.wait()
        return box.reply
    }
}

/// Carries the answer out of the URLSession callback; written once, before the semaphore lets the reader go on.
private nonisolated final class ReplyBox: @unchecked Sendable {
    var reply = HttpReply(status: 0, body: "", error: "No answer.")
}

extension SyncSettings {
    var isOn: Bool { !url.isEmpty }

    /// One line for Settings: syncing, the last error, or when it last worked.
    func status(isSyncing: Bool) -> String {
        if !isOn { return "Off" }
        if isSyncing { return "Syncing…" }
        if !lastError.isEmpty { return lastError }
        guard let lastSyncAt else { return "Not synced yet" }
        let when = Date(timeIntervalSince1970: Double(lastSyncAt) / 1000)
        let waiting = pending > 0 ? ", \(pending) change\(pending == 1 ? "" : "s") waiting" : ""
        return "Synced \(when.formatted(date: .abbreviated, time: .shortened))\(waiting)"
    }
}
