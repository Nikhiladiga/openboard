import SwiftUI

// Names, symbols, and colors for the core's types, the same ones the Mac app shows
// (Sources/OpenBoard/Presentation.swift and Theme.swift).

extension Project: Identifiable {}
extension Lane: Identifiable {}
extension TaskItem: Identifiable {}
extension TaskLabel: Identifiable {}
extension Module: Identifiable {}
extension Pin: Identifiable {}

extension TaskStatus {
    static let all: [TaskStatus] = [.backlog, .todo, .doing, .done]

    var title: String {
        switch self {
        case .backlog: return "Backlog"
        case .todo: return "To Do"
        case .doing: return "In Progress"
        case .done: return "Done"
        }
    }

    var symbol: String {
        switch self {
        case .backlog: return "circle.dashed"
        case .todo: return "circle"
        case .doing: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .backlog, .todo: return .secondary
        case .doing: return .orange
        case .done: return .green
        }
    }
}

extension TaskKind {
    static let all: [TaskKind] = [.task, .feature, .improvement, .bug]

    var title: String {
        switch self {
        case .task: return "Task"
        case .feature: return "Feature"
        case .improvement: return "Improvement"
        case .bug: return "Bug"
        }
    }

    var symbol: String {
        switch self {
        case .task: return "checkmark.square"
        case .feature: return "sparkles"
        case .improvement: return "arrow.up.forward.square"
        case .bug: return "ant"
        }
    }

    var color: Color {
        switch self {
        case .task: return .blue
        case .feature: return .indigo
        case .improvement: return .green
        case .bug: return .red
        }
    }
}

extension Priority {
    static let all: [Priority] = [.urgent, .high, .medium, .low, .noPriority]

    var title: String {
        switch self {
        case .urgent: return "Urgent"
        case .high: return "High"
        case .medium: return "Medium"
        case .low: return "Low"
        case .noPriority: return "No priority"
        }
    }

    var symbol: String {
        switch self {
        case .urgent: return "exclamationmark.square.fill"
        case .high: return "chevron.up.2"
        case .medium: return "chevron.up"
        case .low: return "chevron.down"
        case .noPriority: return "minus"
        }
    }

    var color: Color {
        switch self {
        case .urgent: return .red
        case .high: return .orange
        case .medium: return .yellow
        case .low: return .blue
        case .noPriority: return .secondary
        }
    }
}

/// Color tokens stored with projects and labels. Unknown tokens fall back to gray.
enum Palette {
    static let tokens = ["indigo", "blue", "teal", "green", "yellow", "orange", "red", "pink", "purple", "gray"]

    static func color(_ token: String) -> Color {
        switch token {
        case "indigo": return .indigo
        case "blue": return .blue
        case "teal": return .teal
        case "green": return .green
        case "yellow": return .yellow
        case "orange": return .orange
        case "red": return .red
        case "pink": return .pink
        case "purple": return .purple
        default: return .gray
        }
    }
}

enum ProjectIcons {
    static let all = [
        "star.fill", "bookmark.fill", "heart.fill", "flag.fill", "bolt.fill", "bell.fill", "lightbulb.fill",
        "folder.fill", "tray.full.fill", "calendar", "envelope.fill", "doc.fill", "book.fill", "person.2.fill",
        "wrench.and.screwdriver.fill", "moon.fill", "sun.max.fill", "leaf.fill", "cloud.fill", "pawprint.fill",
        "gift.fill", "fork.knife", "dumbbell.fill", "airplane", "music.note", "paintpalette.fill", "video.fill",
        "chevron.left.forwardslash.chevron.right", "house.fill", "briefcase.fill", "cart.fill", "camera.fill",
        "gamecontroller.fill", "graduationcap.fill", "sparkles", "chart.bar.fill", "building.2.fill", "car.fill",
        "figure.run", "flame.fill", "tag.fill", "key.fill", "puzzlepiece.fill", "trophy.fill", "target",
        "hammer.fill", "globe", "laptopcomputer", "iphone", "headphones", "server.rack", "shield.fill", "atom",
        "shippingbox.fill", "pencil", "note.text",
    ]

    /// A project icon is an SF Symbol name or a single emoji.
    static func isEmoji(_ icon: String) -> Bool {
        guard let first = icon.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation || (first.properties.isEmoji && first.value > 0x7F)
    }
}

/// A project's symbol or emoji on a tile of its color.
struct ProjectBadge: View {
    let project: Project
    var size: CGFloat = 30

    var body: some View {
        let color = Palette.color(project.color)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous).fill(color.opacity(0.18))
            if ProjectIcons.isEmoji(project.icon) {
                Text(project.icon).font(.system(size: size * 0.56))
            } else {
                Image(systemName: project.icon.isEmpty ? "folder.fill" : project.icon)
                    .font(.system(size: size * 0.48, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Due dates cross into Rust as `YYYY-MM-DD` strings in the user's time zone.
enum Day {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static var today: String { string(from: Date()) }

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }

    static func date(from string: String?) -> Date? {
        guard let string else { return nil }
        return formatter.date(from: string)
    }

    static func string(daysFromToday offset: Int) -> String {
        string(from: Calendar.current.date(byAdding: .day, value: offset, to: Date()) ?? Date())
    }

    static func label(for day: String) -> String {
        if day == today { return "Today" }
        if day == string(daysFromToday: 1) { return "Tomorrow" }
        if day == string(daysFromToday: -1) { return "Yesterday" }
        guard let date = date(from: day) else { return day }
        let sameYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
        return sameYear
            ? date.formatted(.dateTime.month(.abbreviated).day())
            : date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    static func isOverdue(_ day: String) -> Bool {
        day < today
    }
}

extension Error {
    var userMessage: String {
        guard let error = self as? CoreError else { return localizedDescription }
        switch error {
        case .Storage(let message), .InvalidInput(let message), .Import(let message): return message
        case .NotFound: return "That item no longer exists."
        }
    }
}

func counted(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}

/// A small rounded tag: a label, a due date, a module.
struct Chip<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 4) { content }
            .font(.caption.weight(.medium))
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
    }
}

struct LabelChip: View {
    let label: TaskLabel

    var body: some View {
        Chip {
            Circle().fill(Palette.color(label.color)).frame(width: 7, height: 7)
            Text(label.name)
        }
    }
}

struct DueChip: View {
    let day: String
    let isDone: Bool

    var body: some View {
        Chip {
            Image(systemName: "calendar")
            Text(Day.label(for: day))
        }
        .foregroundStyle(!isDone && Day.isOverdue(day) ? Color.red : Color.secondary)
    }
}

struct KindIcon: View {
    let kind: TaskKind
    var size: CGFloat = 18

    var body: some View {
        Image(systemName: kind.symbol)
            .font(.system(size: size * 0.62, weight: .semibold))
            .foregroundStyle(kind.color)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: size * 0.25, style: .continuous).fill(kind.color.opacity(0.14)))
            .accessibilityLabel(kind.title)
    }
}

struct PriorityIcon: View {
    let priority: Priority

    var body: some View {
        Image(systemName: priority.symbol)
            .font(.caption.weight(.bold))
            .foregroundStyle(priority.color)
            .accessibilityLabel(priority.title)
    }
}

/// A row of color dots for picking a project's or a label's color.
struct ColorTokenPicker: View {
    @Binding var token: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(Palette.tokens, id: \.self) { candidate in
                    Button {
                        token = candidate
                    } label: {
                        Circle()
                            .fill(Palette.color(candidate))
                            .frame(width: 28, height: 28)
                            .overlay {
                                if candidate == token {
                                    Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(candidate.capitalized)
                }
            }
            .padding(.vertical, 4)
        }
    }
}
