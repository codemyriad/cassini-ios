import SwiftUI
import UIKit

/// Keep the native switch's gestures and sizing. SwiftUI's tint only sets the track.
struct InkSwitchStyle: ToggleStyle {
    @Environment(\.colorScheme) private var scheme
    let switchLabel: String
    var switchIdentifier: String?
    var topAligned = false

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if scheme == .light && !topAligned {
            let toggle = Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch).tint(Color.ink)
            if let switchIdentifier { toggle.accessibilityIdentifier(switchIdentifier) }
            else { toggle }
        } else {
            HStack(alignment: topAligned ? .top : .center, spacing: 12) {
                configuration.label.frame(maxWidth: .infinity, alignment: .leading)
                if scheme == .dark {
                    DarkSwitch(isOn: configuration.$isOn, label: switchLabel, identifier: switchIdentifier)
                        .fixedSize()
                } else {
                    Toggle(switchLabel, isOn: configuration.$isOn)
                        .labelsHidden().toggleStyle(.switch).tint(Color.ink)
                }
            }
        }
    }
}

private struct DarkSwitch: UIViewRepresentable {
    @Binding var isOn: Bool
    let label: String
    let identifier: String?

    func makeUIView(context: Context) -> UISwitch {
        let control = UISwitch()
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISwitch, context: Context) {
        context.coordinator.binding = $isOn
        control.accessibilityLabel = label
        control.accessibilityIdentifier = identifier
        control.isEnabled = context.environment.isEnabled
        control.onTintColor = UIColor(Color.ink)
        control.thumbTintColor = UIColor(isOn ? Color.ground : Color.ink)
        if control.isOn != isOn {
            control.setOn(isOn, animated: context.transaction.animation != nil)
        }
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
