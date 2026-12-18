import SwiftUI

extension Color {
    // Preserve the light surfaces, including wells that were sunken.
    static let sheetGround = Color(light: UIColor(Color.ground), dark: UIColor(Color.sidebarGnome))
    static let sheetPresentationGround = Color(light: UIColor(Color.raised), dark: UIColor(Color.sidebarGnome))
    static let sheetChip = Color(light: UIColor(Color.sunken.opacity(0.6)), dark: UIColor(Color.raised))
    static let sheetWell = Color(light: UIColor(Color.sunken), dark: UIColor(Color.raised))
}

extension View {
    /// Follow the presentation's corners without changing its size, detents or hit testing.
    func sheetEdge() -> some View {
        overlay {
            ContainerRelativeShape()
                .strokeBorder(Color.ink.opacity(0.14), lineWidth: 1)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }

    func sheetListBackground(systemInLight: Bool = false) -> some View {
        modifier(SheetListBackground(systemInLight: systemInLight))
    }

    func sheetRows() -> some View {
        modifier(SheetRows())
    }
}

private struct SheetRows: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if scheme == .dark {
            content.listRowBackground(Color.raised).listRowSeparatorTint(Color.line)
        } else {
            content
        }
    }
}

private struct SheetListBackground: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let systemInLight: Bool

    func body(content: Content) -> some View {
        if scheme == .light && systemInLight {
            content
        } else {
            content.scrollContentBackground(.hidden).background(Color.sheetGround)
        }
    }
}
