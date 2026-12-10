import SwiftUI

/// A work item: its title and notes, where it stands, and its history.
///
/// Title, notes, type, priority, due date, and module are edited in place and saved a moment after
/// the last change (and when the screen closes). Lane and labels save at once.
struct TaskDetailScreen: View {
    let projectID: String
    let taskID: String
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss
    /// The work item as the store has it, and as the form shows it. They differ while an edit waits to be saved.
    @State private var saved: TaskItem?
    @State private var draft: TaskItem?
    @State private var data = ProjectData()
    @State private var history: [TaskChange] = []
    @State private var loaded = false
    @State private var confirmingDelete = false
    @State private var editingNotes = false
    /// Typing the first character of empty notes must not swap the field for the formatted view.
    @FocusState private var notesFocused: Bool

    var body: some View {
        Group {
            if let task = Binding($draft) {
                form(task)
            } else if loaded {
                ContentUnavailableView(
                    "Work Item Not Found",
                    systemImage: "questionmark.square.dashed",
                    description: Text("It may have been deleted on another device.")
                )
            } else {
                Color.clear
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.revision) { load() }
        .task(id: draft) {
            // Typing saves once it pauses.
            try? await Task.sleep(nanoseconds: 900_000_000)
            if !Task.isCancelled { save() }
        }
        .onDisappear { save() }
    }

    private func form(_ task: Binding<TaskItem>) -> some View {
        let item = task.wrappedValue
        return Form {
            Section {
                TextField("Title", text: task.title, axis: .vertical)
                    .font(.headline)
            }
            notesSection(task)
            detailsSection(task)
            labelsSection(item)
            actionsSection(item)
            historySection
        }
        .scrollContentBackground(.hidden)
        .background(ThemeBackdrop(project: app.project(projectID)))
        .navigationTitle("\(app.project(projectID)?.key ?? "")-\(item.number)")
        .confirmationDialog("Delete this work item?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                draft = nil
                saved = nil
                app.perform { try app.store.deleteTask(id: item.id) }
                dismiss()
            }
        } message: {
            Text("This can't be undone. Archive it instead to keep it.")
        }
    }

    /// Notes are Markdown: shown formatted, with checkboxes that tick, until Edit shows the text itself.
    private func notesSection(_ task: Binding<TaskItem>) -> some View {
        let notes = task.wrappedValue.notes
        return Section {
            if editingNotes || notes.isEmpty {
                TextField("Notes (Markdown)", text: task.notes, axis: .vertical)
                    .lineLimit(3...)
                    .focused($notesFocused)
                    .onChange(of: notesFocused) { _, focused in
                        if focused { editingNotes = true }
                    }
            } else {
                MarkdownText(text: notes) { line in
                    task.wrappedValue.notes = MarkdownText.togglingCheck(in: notes, line: line)
                }
            }
        } header: {
            HStack {
                Text("Notes")
                Spacer()
                if !notes.isEmpty {
                    Button(editingNotes ? "Done" : "Edit") { editingNotes.toggle() }
                        .font(.footnote)
                }
            }
        }
    }

    private func detailsSection(_ task: Binding<TaskItem>) -> some View {
        let item = task.wrappedValue
        return Section {
            Picker("Lane", selection: laneBinding(item)) {
                ForEach(data.lanes) { lane in
                    Label(lane.name, systemImage: lane.status.symbol).tag(lane.id)
                }
            }
            .disabled(item.archivedAt != nil)
            Picker("Type", selection: task.kind) {
                ForEach(TaskKind.all, id: \.self) { kind in
                    Label(kind.title, systemImage: kind.symbol).tag(kind)
                }
            }
            Picker("Priority", selection: task.priority) {
                ForEach(Priority.all, id: \.self) { priority in
                    Text(priority.title).tag(priority)
                }
            }
            Toggle("Due Date", isOn: hasDueDate(task))
            if item.dueDate != nil {
                DatePicker("Due", selection: dueDate(task), displayedComponents: .date)
            }
            if !data.modules.isEmpty {
                Picker("Module", selection: task.moduleId) {
                    Text("None").tag(String?.none)
                    ForEach(data.modules) { module in
                        Text(module.name).tag(String?.some(module.id))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func labelsSection(_ item: TaskItem) -> some View {
        if !data.labels.isEmpty {
            Section("Labels") {
                ForEach(data.labels) { label in
                    Button {
                        toggle(label, on: item)
                    } label: {
                        HStack(spacing: 10) {
                            Circle().fill(Palette.color(label.color)).frame(width: 10, height: 10)
                            Text(label.name).foregroundStyle(Color.primary)
                            Spacer()
                            if item.labelIds.contains(label.id) {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            }
        }
    }

    private func actionsSection(_ item: TaskItem) -> some View {
        Section {
            if item.archivedAt != nil {
                Button {
                    act { try app.store.restoreTask(id: item.id) }
                } label: {
                    Label("Restore to the Board", systemImage: "arrow.uturn.backward")
                }
            } else {
                if item.status != .done {
                    Button {
                        act { try app.store.setTaskStatus(id: item.id, status: .done) }
                    } label: {
                        Label("Mark Done", systemImage: "checkmark.circle")
                    }
                }
                pinButton(item)
                Button {
                    act { try app.store.archiveTask(id: item.id) }
                } label: {
                    Label("Archive", systemImage: "archivebox")
                }
            }
            Button(role: .destructive) {
                confirmingDelete = true
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private func pinButton(_ item: TaskItem) -> some View {
        let pinned = data.isPinned(item)
        return Button {
            save()
            if pinned {
                app.perform { try app.store.unpinItem(kind: .task, itemId: item.id) }
            } else {
                app.perform { try app.store.pinItem(kind: .task, itemId: item.id) }
            }
        } label: {
            Label(pinned ? "Unpin" : "Pin to the Top of the List", systemImage: pinned ? "pin.slash" : "pin")
        }
    }

    @ViewBuilder
    private var historySection: some View {
        if !history.isEmpty {
            Section("History") {
                ForEach(Array(history.enumerated()), id: \.offset) { _, change in
                    HistoryRow(change: change)
                }
            }
        }
    }

    // MARK: Loading and saving

    private func load() {
        data = ProjectData.load(projectID, from: app)
        let found = data.tasks.first { $0.id == taskID }
            ?? ((try? app.store.archivedTasks(projectId: projectID)) ?? []).first { $0.id == taskID }
        // An edit still waiting to be saved stays in the form; it is saved over what was loaded.
        if draft == saved || found == nil {
            draft = found
        }
        saved = found
        history = (try? app.store.taskHistory(taskId: taskID)) ?? []
        loaded = true
    }

    private func save() {
        guard var edited = draft, let before = saved, edited != before else { return }
        if edited.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            edited.title = before.title
        }
        let typed = draft
        guard let result = app.perform({ try app.store.updateTask(task: edited) }) else {
            // The store said no (and an alert says why): show what it has.
            draft = before
            return
        }
        saved = result
        if draft == typed { draft = result }
    }

    /// Saves any waiting edit, then does something that changes the work item in the store.
    private func act(_ change: () throws -> TaskItem) {
        save()
        if let result = app.perform(change) {
            saved = result
            draft = result
        }
    }

    private func laneBinding(_ item: TaskItem) -> Binding<String> {
        Binding(
            get: { item.laneId },
            set: { laneID in
                guard laneID != item.laneId else { return }
                act { try app.store.moveTask(id: item.id, laneId: laneID, index: 0) }
            }
        )
    }

    private func toggle(_ label: TaskLabel, on item: TaskItem) {
        var ids = item.labelIds
        if let index = ids.firstIndex(of: label.id) {
            ids.remove(at: index)
        } else {
            ids.append(label.id)
        }
        act { try app.store.setTaskLabels(taskId: item.id, labelIds: ids) }
    }

    private func hasDueDate(_ task: Binding<TaskItem>) -> Binding<Bool> {
        Binding(
            get: { task.wrappedValue.dueDate != nil },
            set: { on in task.wrappedValue.dueDate = on ? Day.today : nil }
        )
    }

    private func dueDate(_ task: Binding<TaskItem>) -> Binding<Date> {
        Binding(
            get: { Day.date(from: task.wrappedValue.dueDate) ?? Date() },
            set: { date in task.wrappedValue.dueDate = Day.string(from: date) }
        )
    }
}

private struct HistoryRow: View {
    let change: TaskChange

    private var summary: String {
        switch change.field {
        case "created": return "Created in \(change.newValue)"
        case "archived": return "Archived"
        case "restored": return "Restored"
        case "notes": return "Notes edited"
        default:
            let field = change.field.prefix(1).uppercased() + String(change.field.dropFirst())
            if change.oldValue.isEmpty { return "\(field): \(change.newValue)" }
            if change.newValue.isEmpty { return "\(field): \(change.oldValue) removed" }
            return "\(field): \(change.oldValue) → \(change.newValue)"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(summary).font(.subheadline)
            Text(Date(timeIntervalSince1970: Double(change.at) / 1000).formatted(date: .abbreviated, time: .shortened))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// A new work item: a title, the lane it starts in, and optionally its type and priority.
struct NewTaskSheet: View {
    let projectID: String
    let lanes: [Lane]
    @State var laneID: String
    @State private var title = ""
    @State private var kind = TaskKind.task
    @State private var priority = Priority.noPriority
    @FocusState private var titleFocused: Bool
    @EnvironmentObject private var app: AppState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Title", text: $title, axis: .vertical)
                    .focused($titleFocused)
                Picker("Lane", selection: $laneID) {
                    ForEach(lanes) { lane in
                        Text(lane.name).tag(lane.id)
                    }
                }
                Picker("Type", selection: $kind) {
                    ForEach(TaskKind.all, id: \.self) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                Picker("Priority", selection: $priority) {
                    ForEach(Priority.all, id: \.self) { priority in
                        Text(priority.title).tag(priority)
                    }
                }
            }
            .navigationTitle("New Work Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { create() }
                        .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || laneID.isEmpty)
                }
            }
            .onAppear { titleFocused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func create() {
        let created = app.perform { () -> TaskItem in
            var task = try app.store.createTask(laneId: laneID, title: title, atTop: false)
            if kind != .task || priority != .noPriority {
                task.kind = kind
                task.priority = priority
                task = try app.store.updateTask(task: task)
            }
            return task
        }
        if created != nil { dismiss() }
    }
}
