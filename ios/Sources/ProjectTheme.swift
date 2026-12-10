import SwiftUI
import UIKit

// A project's theme, as the Mac app stores it: up to three `#RRGGBB` colors and an intensity from
// 0 to 100. On the iPhone it is a gradient behind the project's screens. The Mac's light/dark
// sidebar mode and grain have no place here; they are kept as they are.

extension Color {
    init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    var hex: String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        UIColor(self).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        func byte(_ component: CGFloat) -> Int { Int((min(max(component, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
    }
}

enum ProjectTheme {
    static let maxColors = 3

    /// The theme colors, or the project color when none are set.
    static func colors(of project: Project) -> [Color] {
        let colors = project.themeColors.compactMap { Color(hex: $0) }
        return colors.isEmpty ? [Palette.color(project.color)] : Array(colors.prefix(maxColors))
    }
}

/// The theme gradient over the system background, behind a project's board, lists, and work items.
struct ThemeBackdrop: View {
    let project: Project?

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground)
            if let project {
                let colors = ProjectTheme.colors(of: project)
                let intensity = Double(min(max(project.themeIntensity, 0), 100)) / 100
                LinearGradient(
                    colors: colors.count == 1 ? [colors[0], colors[0].opacity(0.4)] : colors,
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .opacity(0.06 + 0.34 * intensity)
            }
        }
        .ignoresSafeArea()
    }
}
