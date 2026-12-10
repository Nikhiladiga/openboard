import SwiftUI

/// A new project, or an existing one's name, key, look, and lanes.
struct ProjectEditor: View {
    /// `nil` makes a new project.
    let projectID: String?
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var key = ""
    @State private var icon = ""
    @State private var color = "indigo"
    @State private var notes = ""
    @State private var themeColors: [Color] = []
    @State private var themeIntensity = 50.0
    /// The theme as it was loaded, so a project whose theme wasn't touched keeps the Mac's exact colors.
    @State private var loadedTheme: [String] = []
    @State private var lanes: [Lane] = []
    @State private var loaded = false
    @State private var newLaneName = ""
    @State private var newLaneStatus = TaskStatus.doing
    @State private var renaming: Lane?
    @State private var renamedTo = ""
    @State private var confirmingDelete = false

    private var existing: Project? {
        projectID.flatMap { app.project($0) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                    TextField(projectID == nil ? "Key (optional, like WEB)" : "Key", text: $key)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                } footer: {
                    Text("The key starts each work item's id, like WEB-12.")
                }

                Section("Color") {
                    ColorTokenPicker(token: $color)
                }

                iconSection
                themeSection

                if existing != nil {
                    Section("Notes") {
                        TextField("Notes", text: $notes, axis: .vertical)
                            .lineLimit(2...8)
                    }
                    lanesSection
                    removalSection
                }
            }
            .navigationTitle(projectID == nil ? "New Project" : "Project Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(projectID == nil ? "Create" : "Save") { save() }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .task(id: app.revision) { load() }
            .alert("Rename Lane", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $renamedTo)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    if let lane = renaming {
                        app.perform { try app.store.renameLane(id: lane.id, name: renamedTo) }
                    }
                }
            }
            .confirmationDialog(
                "Delete “\(name)” and everything in it?",
                isPresented: $confirmingDelete,
                titleVisibility: .visible
            ) {
                Button("Delete Project", role: .destructive) {
                    if let projectID, app.perform({ try app.store.deleteProject(id: projectID) }) != nil {
                        dismiss()
                    }
                }
            } message: {
                Text("This deletes it on every synced device and can't be undone.")
            }
        }
    }

    private var iconSection: some View {
        let tint = Palette.color(color)
        return Section("Icon") {
            TextField("An emoji, or pick a symbol below", text: $icon)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 40), spacing: 8)], spacing: 8) {
                ForEach(ProjectIcons.all, id: \.self) { symbol in
                    IconChoice(symbol: symbol, isChosen: icon == symbol, tint: tint) {
                        icon = symbol
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var themeSection: some View {
        Section {
            ForEach(themeColors.indices, id: \.self) { index in
                ColorPicker("Color \(index + 1)", selection: $themeColors[index], supportsOpacity: false)
            }
            .onDelete { offsets in themeColors.remove(atOffsets: offsets) }
            if themeColors.count < ProjectTheme.maxColors {
                Button {
                    themeColors.append(themeColors.last ?? Palette.color(color))
                } label: {
                    Label("Add Color", systemImage: "plus")
                }
            }
            if !themeColors.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Intensity").font(.subheadline)
                    Slider(value: $themeIntensity, in: 0...100, step: 1)
                }
            }
        } header: {
            Text("Theme")
        } footer: {
            Text("Up to three colors make a gradient behind the project, here and in the Mac app's window. Swipe a color to remove it; with none, the project color is used.")
        }
    }

    private var removalSection: some View {
        Section {
            Button {
                archive()
            } label: {
                Label("Archive Project", systemImage: "archivebox")
            }
            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Label("Delete Project", systemImage: "trash")
            }
        } footer: {
            Text("An archived project leaves Home and search; bring it back from Settings.")
        }
    }

    private var lanesSection: some View {
        Section {
            ForEach(lanes) { lane in
                HStack {
                    Image(systemName: lane.status.symbol).foregroundStyle(lane.status.color)
                    Text(lane.name)
                    Spacer()
                    Text(lane.status.title).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    renamedTo = lane.name
                    renaming = lane
                }
                .swipeActions(edge: .trailing) {
                    if lane.status != .backlog, lanes.count > 1 {
                        Button(role: .destructive) {
                            delete(lane)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .onMove(perform: moveLanes)
            HStack {
                TextField("New lane", text: $newLaneName)
                Picker("Kind", selection: $newLaneStatus) {
                    ForEach([TaskStatus.todo, .doing, .done], id: \.self) { status in
                        Text(status.title).tag(status)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                Button("Add") { addLane() }
                    .buttonStyle(.borderless)
                    .disabled(newLaneName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Lanes")
        } footer: {
            Text("Tap a lane to rename it, hold to reorder, swipe to delete. A deleted lane's work items move to the lane before it.")
        }
    }

    private func load() {
        guard let projectID else { return }
        lanes = (try? app.store.lanes(projectId: projectID)) ?? []
        guard !loaded, let project = app.project(projectID) else { return }
        loaded = true
        name = project.name
        key = project.key
        icon = project.icon
        color = project.color
        notes = project.notes
        themeColors = project.themeColors.compactMap { Color(hex: $0) }
        themeIntensity = Double(min(max(project.themeIntensity, 0), 100))
        loadedTheme = themeColors.map(\.hex)
    }

    private func save() {
        if var project = existing {
            project.name = name
            project.key = key
            project.icon = icon.trimmingCharacters(in: .whitespaces)
            project.color = color
            project.notes = notes
            let theme = themeColors.map(\.hex)
            if theme != loadedTheme { project.themeColors = theme }
            project.themeIntensity = Int64(themeIntensity)
            if app.perform({ try app.store.updateProject(project: project) }) != nil { dismiss() }
        } else {
            let draft = NewProject(
                name: name, key: key, icon: icon.trimmingCharacters(in: .whitespaces), color: color,
                themeColors: themeColors.map(\.hex), themeMode: .auto, themeIntensity: Int64(themeIntensity), themeGrain: 0
            )
            if app.perform({ try app.store.createProjectFrom(draft: draft) }) != nil { dismiss() }
        }
    }

    private func archive() {
        guard let projectID else { return }
        if app.perform({ try app.store.setProjectArchived(id: projectID, archived: true) }) != nil { dismiss() }
    }

    private func addLane() {
        guard let projectID else { return }
        let created = app.perform {
            try app.store.createLane(projectId: projectID, name: newLaneName, status: newLaneStatus)
        }
        if created != nil { newLaneName = "" }
    }

    private func delete(_ lane: Lane) {
        guard lanes.count > 1, let index = lanes.firstIndex(where: { $0.id == lane.id }) else { return }
        let target = index > 0 ? lanes[index - 1] : lanes[index + 1]
        app.perform { try app.store.deleteLane(id: lane.id, moveTasksTo: target.id) }
    }

    /// `moveLane` counts places among the board lanes: the backlog, always first, isn't one of them.
    private func moveLanes(from source: IndexSet, to destination: Int) {
        guard let from = source.first else { return }
        let lane = lanes[from]
        guard lane.status != .backlog else { return }
        let backlogs = lanes.filter { $0.status == .backlog }.count
        let place = (destination > from ? destination - 1 : destination) - backlogs
        app.perform { try app.store.moveLane(id: lane.id, index: UInt32(max(place, 0))) }
    }
}

private struct IconChoice: View {
    let symbol: String
    let isChosen: Bool
    let tint: Color
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            Image(systemName: symbol)
                .frame(width: 38, height: 38)
                .foregroundStyle(isChosen ? Color.white : tint)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(isChosen ? tint : tint.opacity(0.12))
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(symbol)
    }
}

/// Projects taken off Home. They keep everything and come back with a tap.
struct ArchivedProjectsScreen: View {
    @EnvironmentObject private var app: AppState
    @State private var projects: [Project] = []

    var body: some View {
        List {
            ForEach(projects) { project in
                HStack(spacing: 12) {
                    ProjectBadge(project: project, size: 26)
                    Text(project.name)
                    Spacer()
                    Button("Restore") {
                        app.perform { try app.store.setProjectArchived(id: project.id, archived: false) }
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .overlay {
            if projects.isEmpty {
                ContentUnavailableView("No Archived Projects", systemImage: "archivebox")
            }
        }
        .navigationTitle("Archived Projects")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.revision) {
            projects = ((try? app.store.projects(includeArchived: true)) ?? []).filter(\.archived)
        }
    }
}
