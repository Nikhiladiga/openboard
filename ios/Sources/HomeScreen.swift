import SwiftUI

/// Across all projects: what is overdue, due this week, and in progress, then the projects.
struct HomeScreen: View {
    @EnvironmentObject private var app: AppState
    @State private var tasks: [TaskItem] = []
    @State private var creatingProject = false

    private var unfinished: [TaskItem] {
        tasks.filter { $0.status != .done }
    }

    private var overdue: [TaskItem] {
        unfinished.filter { $0.dueDate.map(Day.isOverdue) ?? false }.sorted { ($0.dueDate ?? "") < ($1.dueDate ?? "") }
    }

    private var dueThisWeek: [TaskItem] {
        let horizon = Day.string(daysFromToday: 7)
        return unfinished
            .filter { task in task.dueDate.map { !Day.isOverdue($0) && $0 <= horizon } ?? false }
            .sorted { ($0.dueDate ?? "") < ($1.dueDate ?? "") }
    }

    private var inProgress: [TaskItem] {
        unfinished.filter { $0.status == .doing }
    }

    var body: some View {
        List {
            if app.projects.isEmpty {
                Section {
                    ContentUnavailableView {
                        Label("No Projects Yet", systemImage: "square.stack.3d.up")
                    } description: {
                        Text("Create a project, or turn on sync in Settings to bring your projects over from the Mac.")
                    } actions: {
                        Button("New Project") { creatingProject = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else {
                taskSection("Overdue", symbol: "exclamationmark.circle", tasks: overdue)
                taskSection("Due This Week", symbol: "calendar", tasks: dueThisWeek)
                taskSection("In Progress", symbol: "circle.lefthalf.filled", tasks: inProgress)
                Section("Projects") {
                    ForEach(app.projects) { project in
                        NavigationLink(value: Route.project(project.id)) {
                            ProjectRow(project: project, tasks: tasks.filter { $0.projectId == project.id })
                        }
                    }
                    .onMove(perform: moveProjects)
                }
            }
        }
        .navigationTitle("OpenBoard")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    creatingProject = true
                } label: {
                    Label("New Project", systemImage: "plus")
                }
            }
        }
        .refreshable { await app.syncAndWait() }
        .task(id: app.revision) { load() }
        .sheet(isPresented: $creatingProject) {
            ProjectEditor(projectID: nil)
        }
    }

    @ViewBuilder
    private func taskSection(_ title: String, symbol: String, tasks: [TaskItem]) -> some View {
        if !tasks.isEmpty {
            Section {
                ForEach(Array(tasks.prefix(8))) { task in
                    NavigationLink(value: Route.task(projectID: task.projectId, taskID: task.id)) {
                        TaskRow(task: task, project: app.project(task.projectId), labels: [], showsStatus: false)
                    }
                }
            } header: {
                Label("\(title) (\(tasks.count))", systemImage: symbol)
            }
        }
    }

    private func load() {
        tasks = app.projects.flatMap { project in (try? app.store.tasks(projectId: project.id)) ?? [] }
    }

    private func moveProjects(from source: IndexSet, to destination: Int) {
        guard let from = source.first else { return }
        let project = app.projects[from]
        // `moveProject` counts the place among the other projects, without the one that moves.
        let index = destination > from ? destination - 1 : destination
        app.perform { try app.store.moveProject(id: project.id, index: UInt32(index)) }
    }
}

struct ProjectRow: View {
    let project: Project
    let tasks: [TaskItem]

    var body: some View {
        let done = tasks.filter { $0.status == .done }.count
        HStack(spacing: 12) {
            ProjectBadge(project: project)
            VStack(alignment: .leading, spacing: 4) {
                Text(project.name).font(.body.weight(.medium))
                if tasks.isEmpty {
                    Text("No work items").font(.caption).foregroundStyle(.secondary)
                } else {
                    ProgressView(value: Double(done), total: Double(tasks.count))
                        .tint(Palette.color(project.color))
                    Text("\(done) of \(tasks.count) done").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// One work item in a list: type, id, title, and what is worth knowing at a glance.
struct TaskRow: View {
    let task: TaskItem
    let project: Project?
    let labels: [TaskLabel]
    var showsStatus = true
    var isPinned = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                KindIcon(kind: task.kind, size: 16)
                Text("\(project?.key ?? "")-\(task.number)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if task.priority != .noPriority {
                    PriorityIcon(priority: task.priority)
                }
                Spacer(minLength: 0)
                if isPinned {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary).accessibilityLabel("Pinned")
                }
                if showsStatus {
                    Image(systemName: task.status.symbol)
                        .font(.caption)
                        .foregroundStyle(task.status.color)
                        .accessibilityLabel(task.status.title)
                }
            }
            Text(task.title)
                .font(.body)
                .lineLimit(3)
                .strikethrough(task.status == .done, color: .secondary)
                .foregroundStyle(task.status == .done ? .secondary : .primary)
            if task.dueDate != nil || !labels.isEmpty {
                HStack(spacing: 6) {
                    if let day = task.dueDate {
                        DueChip(day: day, isDone: task.status == .done)
                    }
                    ForEach(Array(labels.prefix(3))) { label in
                        LabelChip(label: label)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// Finds work items, projects, and modules in every project.
struct SearchScreen: View {
    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var results = SearchResults(projects: [], tasks: [], modules: [])

    var body: some View {
        List {
            if !results.projects.isEmpty {
                Section("Projects") {
                    ForEach(results.projects) { project in
                        NavigationLink(value: Route.project(project.id)) {
                            HStack(spacing: 12) {
                                ProjectBadge(project: project, size: 26)
                                Text(project.name)
                            }
                        }
                    }
                }
            }
            if !results.tasks.isEmpty {
                Section("Work Items") {
                    ForEach(results.tasks) { task in
                        NavigationLink(value: Route.task(projectID: task.projectId, taskID: task.id)) {
                            TaskRow(task: task, project: app.project(task.projectId), labels: [])
                        }
                    }
                }
            }
            if !results.modules.isEmpty {
                Section("Modules") {
                    ForEach(results.modules) { module in
                        NavigationLink(value: Route.module(projectID: module.projectId, moduleID: module.id)) {
                            Label(module.name, systemImage: "square.stack.3d.up")
                        }
                    }
                }
            }
        }
        .overlay {
            if query.trimmingCharacters(in: .whitespaces).isEmpty {
                ContentUnavailableView(
                    "Search Everything",
                    systemImage: "magnifyingglass",
                    description: Text("Titles, ids like WEB-12, notes, labels, and modules, in every project.")
                )
            } else if results.projects.isEmpty, results.tasks.isEmpty, results.modules.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        .navigationTitle("Search")
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .onChange(of: query) { _, _ in search() }
        .task(id: app.revision) { search() }
    }

    private func search() {
        results = (try? app.store.search(query: query, limit: 40))
            ?? SearchResults(projects: [], tasks: [], modules: [])
    }
}
