import SwiftUI

/// Notes shown formatted: headings, lists, checklists, quotes, code blocks, rules, and inline bold,
/// italic, code, strikethrough, and links. The notes stay plain Markdown, as on the Mac.
struct MarkdownText: View {
    let text: String
    /// Called with the number of the line whose checkbox was tapped.
    var toggleCheck: ((Int) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(MarkdownBlock.parse(text).enumerated()), id: \.offset) { _, block in
                view(for: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func view(for block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            Text(Self.inline(text))
                .font(Self.headingFont(level))
                .padding(.top, 4)
        case .bullet(let indent, let marker, let text):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).foregroundStyle(.secondary).monospacedDigit()
                Text(Self.inline(text))
            }
            .padding(.leading, CGFloat(indent) * 16)
        case .check(let indent, let isDone, let text, let line):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Button {
                    toggleCheck?(line)
                } label: {
                    Image(systemName: isDone ? "checkmark.square.fill" : "square")
                        .foregroundStyle(isDone ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isDone ? "Done" : "Not done")
                Text(Self.inline(text))
                    .strikethrough(isDone, color: .secondary)
                    .foregroundStyle(isDone ? Color.secondary : Color.primary)
            }
            .padding(.leading, CGFloat(indent) * 16)
        case .quote(let text):
            Text(Self.inline(text))
                .foregroundStyle(.secondary)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.4)).frame(width: 3)
                }
        case .code(let text):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text).font(.footnote.monospaced())
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(uiColor: .tertiarySystemFill)))
        case .rule:
            Divider()
        case .paragraph(let text):
            Text(Self.inline(text))
        }
    }

    private static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title2.bold()
        case 2: return .title3.bold()
        default: return .headline
        }
    }

    /// Bold, italic, code, strikethrough, and links inside one block.
    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    /// `notes` with the checkbox on line `line` flipped.
    static func togglingCheck(in notes: String, line: Int) -> String {
        var lines = notes.components(separatedBy: "\n")
        guard lines.indices.contains(line) else { return notes }
        if let range = lines[line].range(of: "[ ]") {
            lines[line].replaceSubrange(range, with: "[x]")
        } else if let range = lines[line].range(of: "[x]", options: .caseInsensitive) {
            lines[line].replaceSubrange(range, with: "[ ]")
        }
        return lines.joined(separator: "\n")
    }
}

enum MarkdownBlock {
    case heading(Int, String)
    case bullet(indent: Int, marker: String, text: String)
    case check(indent: Int, isDone: Bool, text: String, line: Int)
    case quote(String)
    case code(String)
    case rule
    case paragraph(String)

    static func parse(_ text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []
        var code: [String]?

        func endParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph = []
            }
        }

        for (number, line) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if let lines = code {
                    blocks.append(.code(lines.joined(separator: "\n")))
                    code = nil
                } else {
                    endParagraph()
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(line)
                continue
            }
            if trimmed.isEmpty {
                endParagraph()
                continue
            }
            let leading = line.prefix { $0 == " " || $0 == "\t" }
            let spaces = leading.reduce(0) { width, character in width + (character == "\t" ? 2 : 1) }
            let indent = spaces / 2

            if let level = headingLevel(trimmed) {
                endParagraph()
                blocks.append(.heading(level, String(trimmed.dropFirst(level + 1))))
            } else if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                endParagraph()
                blocks.append(.rule)
            } else if trimmed.hasPrefix(">") {
                endParagraph()
                blocks.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else if let item = listItem(trimmed) {
                endParagraph()
                let body = item.text
                if body.hasPrefix("[ ] ") || body.lowercased().hasPrefix("[x] ") {
                    let isDone = !body.hasPrefix("[ ] ")
                    blocks.append(.check(indent: indent, isDone: isDone, text: String(body.dropFirst(4)), line: number))
                } else {
                    blocks.append(.bullet(indent: indent, marker: item.marker, text: body))
                }
            } else {
                paragraph.append(trimmed)
            }
        }
        if let lines = code {
            blocks.append(.code(lines.joined(separator: "\n")))
        }
        endParagraph()
        return blocks
    }

    /// 1 to 3 for `# `, `## `, `### ` (deeper headings show as level 3).
    private static func headingLevel(_ line: String) -> Int? {
        let hashes = line.prefix { $0 == "#" }.count
        guard hashes >= 1, hashes <= 6, line.dropFirst(hashes).hasPrefix(" ") else { return nil }
        return hashes
    }

    /// The marker to show and the text of `- item`, `* item`, `+ item`, or `1. item`.
    private static func listItem(_ line: String) -> (marker: String, text: String)? {
        for bullet in ["- ", "* ", "+ "] where line.hasPrefix(bullet) {
            return ("•", String(line.dropFirst(2)))
        }
        let digits = line.prefix { $0.isNumber }
        if !digits.isEmpty, digits.count <= 3, line.dropFirst(digits.count).hasPrefix(". ") {
            return ("\(digits).", String(line.dropFirst(digits.count + 2)))
        }
        return nil
    }
}
