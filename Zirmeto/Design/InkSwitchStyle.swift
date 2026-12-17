import SwiftUI
import UIKit

/// Keep the native switch's gestures and sizing. SwiftUI's tint only sets the track.
struct InkSwitchStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    var topAligned = false

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if scheme == .light && !topAligned {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch).tint(Color.ink)
        } else {
            HStack(alignment: topAligned ? .top : .center, spacing: 12) {
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                if scheme == .dark {
                    DarkSwitch(isOn: configuration.$isOn).fixedSize()
                } else {
                    Toggle(isOn: configuration.$isOn) { EmptyView() }
                        .labelsHidden().toggleStyle(.switch).tint(Color.ink)
                }
            }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
            }
        }
    }
}

private struct DarkSwitch: UIViewRepresentable {
    @Binding var isOn: Bool

    func makeUIView(context: Context) -> UISwitch {
        let control = UISwitch()
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISwitch, context: Context) {
        context.coordinator.binding = $isOn
        control.isEnabled = context.environment.isEnabled
        control.onTintColor = UIColor(Color.ink)
        control.thumbTintColor = UIColor(isOn ? Color.ground : Color.ink)
        control.setOn(isOn, animated: context.transaction.animation != nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator(binding: $isOn) }

    @MainActor final class Coordinator: NSObject {
        var binding: Binding<Bool>
        init(binding: Binding<Bool>) { self.binding = binding }

        @objc func changed(_ control: UISwitch) {
            binding.wrappedValue = control.isOn
        }
    }
}
