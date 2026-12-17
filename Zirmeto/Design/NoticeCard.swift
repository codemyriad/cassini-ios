import SwiftUI

struct NoticeCard: View {
    let title: String
    var symbol = "info.circle"
    var body: some View {
        Label(title, systemImage: symbol).font(.subheadline).foregroundStyle(Color.ink)
            .frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(Color.surface, in: RoundedRectangle(cornerRadius: Radius.control))
            .overlay { RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Color.line) }
    }
}
