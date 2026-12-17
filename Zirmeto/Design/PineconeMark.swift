import SwiftUI

/// The product name shown in About, Now Playing, and accessibility surfaces.
enum ProductName {
    static let full = "Zirmeto"
}

struct PineconeMark: View {
    let size: CGFloat

    var body: some View {
        Image(decorative: "Pinecone").renderingMode(.template).resizable().scaledToFit()
            .frame(width: size, height: size).foregroundStyle(Color.ink).accessibilityHidden(true)
    }
}
