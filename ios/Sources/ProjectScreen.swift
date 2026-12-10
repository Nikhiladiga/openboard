import SwiftUI

enum ProjectMode: String, CaseIterable, Identifiable {
    case board, list, modules, labels

    var id: Self { self }

    var title: String {
        switch self {
        case .board: return "Board"
        case .list: return "List"
        case .modules: return "Modules"
        case .labels: return "Labels"
        }
    }
}

/// One project: its board or list, its modules, and its labels.
struct ProjectScreen: View {
    let projectID: String
    @EnvironmentObject private var app: AppState
    @AppStorage("projectMode") private var mode: ProjectMode = .board
    @State private var data = ProjectData()
    @State private var newTask: NewTaskRequest?
    @State private var editingProject = false
    @State private var showingArchive = false

    var body: some View {
        Group {
            if let project = app.project(projectID) {
                VStack(spacing: 0) {
                    Picker("View", selection: $mode) {
                        ForEach(ProjectMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    switch mode {
                    case .board:
                        BoardView(project: project, data: data) { lane in
                            newTask = NewTaskRequest(laneID: lane.id)
                        }
                    case .list:
                        TaskListView(project: project, data: data)
                    case .modules:
                        ModulesView(project: project, data: data)
                    case .labels:
                        LabelsView(project: project, data: data)
                    }
                }
                .navigationTitle(project.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            newTask = NewTaskRequest(laneID: defaultLaneID)
                        } label: {
                            Label("New Work Item", systemImage: "plus")
                        }
                        .disabled(data.lanes.isEmpty)
                        Menu {
                            Button {
                                editingProject = true
                            } label: {
                                Label("Project Settings", systemImage: "slider.horizontal.3")
                            }
                            Button {
                                showingArchive = true
                            } label: {
                                Label("Archived Work Items", systemImage: "archivebox")
                            }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                    }
                }
                .background(ThemeBackdrop(project: project))
                .tint(Palette.color(project.color))
            } else {
                ContentUnavailableView("Project Not Found", systemImage: "questionmark.folder")
            }
        }
        .task(id: app.revision) {
            data = ProjectData.load(projectID, from: app)
        }
        .sheet(item: $newTask) { request in
            NewTaskSheet(projectID: projectID, lanes: data.lanes, laneID: request.laneID)
        }
        .sheet(isPresented: $editingProject) {
            ProjectEditor(projectID: projectID)
        }
        .navigationDestination(isPresented: $showingArchive) {
            ArchivedTasksScreen(projectID: projectID)
        }
    }

    /// New work items start in the first To Do lane, as on the Mac.
    private var defaultLaneID: String {
        (data.lanes.first { $0.status == .todo } ?? data.lanes.first)?.id ?? ""
    }
}

struct NewTaskRequest: Identifiable {
    let id = UUID()
    let laneID: String
}

// MARK: Board

/// The lanes side by side; swipe sideways from one to the next. Hold a card to drag it to another
/// lane or onto another card, or to open its menu.
struct BoardView: View {
    let project: Project
    let data: ProjectData
    let addTask: (Lane) -> Void
    @EnvironmentObject private var app: AppState

    var body: some View {
        GeometryReader { geometry in
            let width = min(max(geometry.size.width * 0.84, 250), 360)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(data.lanes) { lane in
                        LaneColumn(project: project, lane: lane, data: data, addTask: addTask, move: move)
                            .frame(width: width, height: max(geometry.size.height - 12, 100))
                    }
                }
                .padding(.horizontal, 16)
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
    }

    /// Puts a card in `lane`, before `target` or at the end.
    private func move(_ taskID: String, to lane: Lane, before target: TaskItem?) -> Bool {
        guard data.tasks.contains(where: { $0.id == taskID }), target?.id != taskID else { return false }
        let others = data.tasks(in: lane).filter { $0.id != taskID }
        var index = others.count
        if let target, let place = others.firstIndex(where: { $0.id == target.id }) {
            index = place
        }
        app.perform { try app.store.moveTask(id: taskID, laneId: lane.id, index: UInt32(index)) }
        return true
    }
}

private struct LaneColumn: View {
    let project: Project
    let lane: Lane
    let data: ProjectData
    let addTask: (Lane) -> Void
    let move: (String, Lane, TaskItem?) -> Bool
    @EnvironmentObject private var app: AppState

    var body: some View {
        let tasks = data.tasks(in: lane)
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: lane.status.symbol).foregroundStyle(lane.status.color)
                Text(lane.name).font(.subheadline.weight(.semibold))
                Text("\(tasks.count)").font(.subheadline).foregroundStyle(.secondary)
                Spacer()
                Button {
                    addTask(lane)
                } label: {
                    Image(systemName: "plus").font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("New work item in \(lane.name)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(tasks) { task in
                        NavigationLink(value: Route.task(projectID: project.id, taskID: task.id)) {
                            TaskCard(task: task, project: project, data: data)
                        }
                        .buttonStyle(.plain)
                        .draggable(task.id)
                        .dropDestination(for: String.self) { ids, _ in
                            guard let id = ids.first else { return false }
                            return move(id, lane, task)
                        }
                        .contextMenu { TaskMenu(task: task, lanes: data.lanes, isPinned: data.isPinned(task), app: app) }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(.regularMaterial)
        )
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first else { return false }
            return move(id, lane, nil)
        }
    }
}

private struct TaskCard: View {
    let task: TaskItem
    let project: Project
    let data: ProjectData

    var body: some View {
        let labels = data.labels(of: task)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                KindIcon(kind: task.kind, size: 16)
                Text("\(project.key)-\(task.number)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if data.isPinned(task) {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Pinned")
                }
                if task.priority != .noPriority {
                    PriorityIcon(priority: task.priority)
                }
            }
            Text(task.title)
                .font(.subheadline)
                .lineLimit(4)
                .multilineTextAlignment(.leading)
            if task.dueDate != nil || !labels.isEmpty || data.module(of: task) != nil {
                HStack(spacing: 6) {
                    if let day = task.dueDate {
                        DueChip(day: day, isDone: task.status == .done)
                    }
                    if let module = data.module(of: task) {
                        Chip {
                            Image(systemName: "square.stack.3d.up")
                            Text(module.name)
                        }
                        .foregroundStyle(.secondary)
                    }
                    ForEach(Array(labels.prefix(2))) { label in
                        LabelChip(label: label)
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(uiColor: .systemBackground)))
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

/// What can be done to a work item from its card or row: move it, finish it, archive it, delete it.
struct TaskMenu: View {
    let task: TaskItem
    let lanes: [Lane]
    let isPinned: Bool
    /// Handed in, not read from the environment: a menu is shown outside the view that made it.
    let app: AppState

    var body: some View {
        Button {
            if isPinned {
                app.perform { try app.store.unpinItem(kind: .task, itemId: task.id) }
            } else {
                app.perform { try app.store.pinItem(kind: .task, itemId: task.id) }
            }
        } label: {
            Label(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "pin.slash" : "pin")
        }
        if task.status != .done {
            Button {
                app.perform { try app.store.setTaskStatus(id: task.id, status: .done) }
            } label: {
                Label("Mark Done", systemImage: "checkmark.circle")
            }
        }
        Menu {
            ForEach(lanes.filter { $0.id != task.laneId }) { lane in
                Button {
                    app.perform { try app.store.moveTask(id: task.id, laneId: lane.id, index: 0) }
                } label: {
                    Label(lane.name, systemImage: lane.status.symbol)
                }
            }
        } label: {
            Label("Move To", systemImage: "arrow.right")
        }
        Button {
            app.perform { try app.store.archiveTask(id: task.id) }
        } label: {
            Label("Archive", systemImage: "archivebox")
        }
        Button(role: .destructive) {
            app.perform { try app.store.deleteTask(id: task.id) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }
}

// MARK: List

private struct TaskListView: View {
    let project: Project
    let data: ProjectData

    var body: some View {
        if data.tasks.isEmpty {
            ContentUnavailableView(
                "No Work Items",
                systemImage: "checklist",
                description: Text("Tap + to add the first one.")
            )
        } else {
            List {
                PinnedSection(project: project, data: data)
                ForEach(data.lanes) { lane in
                    let tasks = data.tasks(in: lane)
                    if !tasks.isEmpty {
                        Section {
                            TaskRows(tasks: tasks, project: project, data: data)
                        } header: {
                            Label("\(lane.name) (\(tasks.count))", systemImage: lane.status.symbol)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
        }
    }
}

/// What the project has pinned, first in the list: work items and modules, in the order they were pinned.
private struct PinnedSection: View {
    let project: Project
    let data: ProjectData

    var body: some View {
        if !data.pins.isEmpty {
            Section {
                TaskRows(tasks: data.pinnedTasks, project: project, data: data)
                ForEach(data.pinnedModules) { module in
                    NavigationLink(value: Route.module(projectID: project.id, moduleID: module.id)) {
                        Label(module.name, systemImage: "square.stack.3d.up")
                    }
                }
            } header: {
                Label("Pinned", systemImage: "pin")
            }
        }
    }
}

/// Rows of work items with the swipe actions and menu every list of them shares.
struct TaskRows: View {
    let tasks: [TaskItem]
    let project: Project
    let data: ProjectData
    @EnvironmentObject private var app: AppState

    var body: some View {
        ForEach(tasks) { task in
            NavigationLink(value: Route.task(projectID: project.id, taskID: task.id)) {
                TaskRow(task: task, project: project, labels: data.labels(of: task), isPinned: data.isPinned(task))
            }
            .swipeActions(edge: .leading) {
                if task.status != .done {
                    Button {
                        app.perform { try app.store.setTaskStatus(id: task.id, status: .done) }
                    } label: {
                        Label("Done", systemImage: "checkmark.circle")
                    }
                    .tint(.green)
                }
            }
            .swipeActions(edge: .trailing) {
                Button {
                    app.perform { try app.store.archiveTask(id: task.id) }
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
                .tint(.orange)
            }
            .contextMenu { TaskMenu(task: task, lanes: data.lanes, isPinned: data.isPinned(task), app: app) }
        }
    }
}

// MARK: Modules and labels

private struct ModulesView: View {
    let project: Project
    let data: ProjectData
    @EnvironmentObject private var app: AppState
    @State private var editing: ModuleDraft?

    var body: some View {
        List {
            ForEach(data.modules) { module in
                let tasks = data.tasks.filter { $0.moduleId == module.id }
                let done = tasks.filter { $0.status == .done }.count
                NavigationLink(value: Route.module(projectID: project.id, moduleID: module.id)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(module.name).font(.body.weight(.medium))
                        if !module.description.isEmpty {
                            Text(module.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if !tasks.isEmpty {
                            ProgressView(value: Double(done), total: Double(tasks.count))
                        }
                        Text(tasks.isEmpty ? "No work items" : "\(done) of \(tasks.count) done")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .swipeActions(edge: .leading) {
                    let pinned = data.isPinned(module)
                    Button {
                        if pinned {
                            app.perform { try app.store.unpinItem(kind: .module, itemId: module.id) }
                        } else {
                            app.perform { try app.store.pinItem(kind: .module, itemId: module.id) }
                        }
                    } label: {
                        Label(pinned ? "Unpin" : "Pin", systemImage: pinned ? "pin.slash" : "pin")
                    }
                    .tint(.indigo)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        app.perform { try app.store.deleteModule(id: module.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    Button {
                        editing = ModuleDraft(module: module)
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                }
            }
            Button {
                editing = ModuleDraft(projectID: project.id)
            } label: {
                Label("New Module", systemImage: "plus")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sheet(item: $editing) { draft in
            ModuleEditor(draft: draft)
        }
    }
}

struct ModuleDraft: Identifiable {
    let id = UUID()
    var existing: Module?
    var projectID: String
    var name = ""
    var description = ""

    init(projectID: String) {
        self.projectID = projectID
    }

    init(module: Module) {
        existing = module
        projectID = module.projectId
        name = module.name
        description = module.description
    }
}

private struct ModuleEditor: View {
    @State var draft: ModuleDraft
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $draft.name)
                TextField("Description", text: $draft.description, axis: .vertical)
                    .lineLimit(2...6)
            }
            .navigationTitle(draft.existing == nil ? "New Module" : "Edit Module")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        let saved: Module?
        if var module = draft.existing {
            module.name = draft.name
            module.description = draft.description
            saved = app.perform { try app.store.updateModule(module: module) }
        } else {
            saved = app.perform {
                try app.store.createModule(projectId: draft.projectID, name: draft.name, description: draft.description)
            }
        }
        if saved != nil { dismiss() }
    }
}

private struct LabelsView: View {
    let project: Project
    let data: ProjectData
    @EnvironmentObject private var app: AppState
    @State private var editing: LabelDraft?

    var body: some View {
        List {
            ForEach(data.labels) { label in
                let count = data.tasks.filter { $0.labelIds.contains(label.id) }.count
                NavigationLink(value: Route.label(projectID: project.id, labelID: label.id)) {
                    HStack(spacing: 10) {
                        Circle().fill(Palette.color(label.color)).frame(width: 12, height: 12)
                        Text(label.name)
                        Spacer()
                        Text("\(count)").foregroundStyle(.secondary)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        app.perform { try app.store.deleteLabel(id: label.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                    Button {
                        editing = LabelDraft(label: label)
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                }
            }
            Button {
                editing = LabelDraft(projectID: project.id)
            } label: {
                Label("New Label", systemImage: "plus")
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .sheet(item: $editing) { draft in
            LabelEditor(draft: draft)
        }
    }
}

struct LabelDraft: Identifiable {
    let id = UUID()
    var existing: TaskLabel?
    var projectID: String
    var name = ""
    var color = "blue"

    init(projectID: String) {
        self.projectID = projectID
    }

    init(label: TaskLabel) {
        existing = label
        projectID = label.projectId
        name = label.name
        color = label.color
    }
}

private struct LabelEditor: View {
    @State var draft: LabelDraft
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $draft.name)
                ColorTokenPicker(token: $draft.color)
            }
            .navigationTitle(draft.existing == nil ? "New Label" : "Edit Label")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(draft.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func save() {
        let saved: TaskLabel?
        if var label = draft.existing {
            label.name = draft.name
            label.color = draft.color
            saved = app.perform { try app.store.updateLabel(label: label) }
        } else {
            saved = app.perform {
                try app.store.createLabel(projectId: draft.projectID, name: draft.name, color: draft.color)
            }
        }
        if saved != nil { dismiss() }
    }
}

// MARK: Work items of one module or label, and the archive

enum TaskFilter: Hashable {
    case module(String)
    case label(String)
}

struct FilteredTasksScreen: View {
    let projectID: String
    let filter: TaskFilter
    @EnvironmentObject private var app: AppState
    @State private var data = ProjectData()

    private var title: String {
        switch filter {
        case .module(let id): return data.modules.first { $0.id == id }?.name ?? "Module"
        case .label(let id): return data.labels.first { $0.id == id }?.name ?? "Label"
        }
    }

    private var tasks: [TaskItem] {
        switch filter {
        case .module(let id): return data.tasks.filter { $0.moduleId == id }
        case .label(let id): return data.tasks.filter { $0.labelIds.contains(id) }
        }
    }

    var body: some View {
        List {
            if let project = app.project(projectID) {
                TaskRows(tasks: tasks, project: project, data: data)
            }
        }
        .overlay {
            if tasks.isEmpty {
                ContentUnavailableView("No Work Items", systemImage: "checklist")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.revision) {
            data = ProjectData.load(projectID, from: app)
        }
    }
}

/// Work items taken off the board. They keep their history and come back with a swipe.
struct ArchivedTasksScreen: View {
    let projectID: String
    @EnvironmentObject private var app: AppState
    @State private var tasks: [TaskItem] = []

    var body: some View {
        List {
            ForEach(tasks) { task in
                NavigationLink(value: Route.task(projectID: projectID, taskID: task.id)) {
                    TaskRow(task: task, project: app.project(projectID), labels: [])
                }
                .swipeActions(edge: .leading) {
                    Button {
                        app.perform { try app.store.restoreTask(id: task.id) }
                    } label: {
                        Label("Restore", systemImage: "arrow.uturn.backward")
                    }
                    .tint(.blue)
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        app.perform { try app.store.deleteTask(id: task.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .overlay {
            if tasks.isEmpty {
                ContentUnavailableView(
                    "Nothing Archived",
                    systemImage: "archivebox",
                    description: Text("Archive a work item to take it off the board without deleting it.")
                )
            }
        }
        .navigationTitle("Archived")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.revision) {
            tasks = (try? app.store.archivedTasks(projectId: projectID)) ?? []
        }
    }
}
