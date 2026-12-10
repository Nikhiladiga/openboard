import SwiftUI
import UniformTypeIdentifiers

/// Sync with your Turso database, and getting data in and out as a file.
struct SettingsScreen: View {
    @EnvironmentObject private var app: AppState
    @State private var url = ""
    @State private var token = ""
    @State private var exported: JSONFile?
    @State private var exporting = false
    @State private var importing = false
    @State private var pendingImport: String?
    @State private var notice: String?

    private var unchanged: Bool {
        url == app.sync.url && token == app.sync.token
    }

    var body: some View {
        Form {
            Section {
                TextField("libsql://name-org.turso.io", text: $url)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Token", text: $token)
                HStack(alignment: .firstTextBaseline) {
                    Text("Status")
                    Spacer()
                    Text(app.sync.status(isSyncing: app.isSyncing))
                        .foregroundStyle(app.sync.lastError.isEmpty || app.isSyncing ? Color.secondary : Color.red)
                        .multilineTextAlignment(.trailing)
                }
                Button(url.trimmingCharacters(in: .whitespaces).isEmpty && app.sync.isOn ? "Turn Off Sync" : "Save") {
                    app.saveSync(url: url, token: token)
                    url = app.sync.url
                    token = app.sync.token
                }
                .disabled(unchanged)
                Button("Sync Now") { app.syncNow() }
                    .disabled(!app.sync.isOn || app.isSyncing)
            } header: {
                Text("Sync")
            } footer: {
                Text("Your projects are kept in your own Turso database and shared with the Mac app. Paste the database URL and a token from the Turso dashboard, the same two on each device. Everything is also kept on this iPhone, so the app works offline and syncs when it can. Clear the URL to turn sync off.")
            }

            Section {
                Button {
                    if let json = app.read({ try app.store.exportJson() }) {
                        exported = JSONFile(text: json)
                        exporting = true
                    }
                } label: {
                    Label("Export Everything…", systemImage: "square.and.arrow.up")
                }
                Button {
                    importing = true
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                NavigationLink(value: Route.archivedProjects) {
                    Label("Archived Projects", systemImage: "archivebox")
                }
            } header: {
                Text("Data")
            } footer: {
                Text("Exports are JSON files in the format the Mac, Windows, and Linux apps read.")
            }

            Section("About") {
                LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
                Link(destination: URL(string: "https://github.com/igorsyrbu/openboard")!) {
                    Label("OpenBoard on GitHub", systemImage: "link")
                }
            }
        }
        .navigationTitle("Settings")
        .onAppear {
            url = app.sync.url
            token = app.sync.token
        }
        .fileExporter(
            isPresented: $exporting,
            document: exported,
            contentType: .json,
            defaultFilename: "OpenBoard Export \(Day.today)"
        ) { result in
            if case .failure(let error) = result { app.errorMessage = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let file):
                let scoped = file.startAccessingSecurityScopedResource()
                defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                do {
                    pendingImport = try String(contentsOf: file, encoding: .utf8)
                } catch {
                    app.errorMessage = error.localizedDescription
                }
            case .failure(let error):
                app.errorMessage = error.localizedDescription
            }
        }
        .confirmationDialog(
            "Import this file?",
            isPresented: Binding(get: { pendingImport != nil }, set: { if !$0 { pendingImport = nil } }),
            titleVisibility: .visible
        ) {
            Button("Merge") { runImport(.merge) }
            Button("Replace All", role: .destructive) { runImport(.replace) }
        } message: {
            Text("Merge adds the file's projects and work items and updates the ones you already have. Replace All deletes your current data first, on every synced device.")
        }
        .alert(
            "Import Complete",
            isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(notice ?? "")
        }
    }

    private func runImport(_ mode: ImportMode) {
        guard let json = pendingImport else { return }
        pendingImport = nil
        if let summary = app.perform({ try app.store.importJson(json: json, mode: mode) }) {
            notice = "Imported \(counted(Int(summary.projects), "project")) and \(counted(Int(summary.tasks), "work item"))."
        }
    }
}

/// An export, for the system's save sheet.
struct JSONFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var text: String

    init(text: String) {
        self.text = text
    }

    init(configuration: ReadConfiguration) throws {
        text = String(decoding: configuration.file.regularFileContents ?? Data(), as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
