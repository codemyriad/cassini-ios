import SwiftUI

/// The product name shown in About, Now Playing, and accessibility surfaces.
enum ProductName {
    static let full = "Zirmeto"
}

struct PineconeMark: View {
    /// Fraction of the 108-unit adaptive-icon SVG canvas spanned vertically by the
    /// six-arc Pinecone mark (including its 5.4-unit round stroke caps).
    static let drawnHeightFraction: CGFloat = ((85.26 + 2.7) - (31.0 - 2.7)) * 0.69997 / 108.0

    let canvasSize: CGFloat
    let frameSize: CGFloat

    init(size: CGFloat) {
        self.canvasSize = size
        self.frameSize = size
    }

    /// Draws the six-arc Pinecone at a target ink height while keeping a fixed layout box
    /// (for example, the 30 pt Settings icon column).
    init(drawnHeight: CGFloat, frameSize: CGFloat) {
        self.canvasSize = drawnHeight / Self.drawnHeightFraction
        self.frameSize = frameSize
    }

    var body: some View {
        Image(decorative: "Pinecone").renderingMode(.template).resizable().scaledToFit()
            .frame(width: canvasSize, height: canvasSize)
            .frame(width: frameSize, height: frameSize)
            .foregroundStyle(Color.ink).accessibilityHidden(true)
    }
}
