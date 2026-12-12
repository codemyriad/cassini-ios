import SwiftUI
import UIKit

extension View {
    /// The title and display mode of the system back button over this screen, e.g. arrow-only with "Back to all
    /// meetings" for VoiceOver; nil title with `.default` keeps the system's. UIKit reads it from the screen below, so
    /// it is set there and restored once this screen leaves the stack. The button stays the system's, with its swipe
    /// back; VoiceOver reads `accessibilityLabel`, and the title names the screen in the button's long-press menu.
    func backButtonTitle(_ title: String?,
                         accessibilityLabel: String? = nil,
                         displayMode: UINavigationItem.BackButtonDisplayMode = .default) -> some View {
        background(BackButtonTitle(title: title, accessibilityLabel: accessibilityLabel, displayMode: displayMode)
            .frame(width: 0, height: 0).accessibilityHidden(true))
    }
}

private struct BackButtonTitle: UIViewControllerRepresentable {
    let title: String?
    let accessibilityLabel: String?
    let displayMode: UINavigationItem.BackButtonDisplayMode

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.backTitle = title
        controller.backAccessibilityLabel = accessibilityLabel
        controller.backDisplayMode = displayMode
        controller.apply()
    }

    final class Controller: UIViewController {
        var backTitle: String?
        var backAccessibilityLabel: String?
        var backDisplayMode: UINavigationItem.BackButtonDisplayMode = .default
        private weak var appliedItem: UINavigationItem?
        private weak var appliedBarButtonItem: UIBarButtonItem?

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            if parent == nil {
                restore()
            } else {
                apply()
            }
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            apply()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            if navigationController == nil {
                restore()
            }
        }

        /// Sets the title and display mode on the navigation item of the screen below the one that holds this controller.
        func apply() {
            guard let navigation = navigationController else { return }
            var screen: UIViewController = self
            while let parent = screen.parent, parent !== navigation { screen = parent }
            guard let index = navigation.viewControllers.firstIndex(of: screen), index > 0 else { return }
            let item = navigation.viewControllers[index - 1].navigationItem
            if backDisplayMode == .minimal, let backAccessibilityLabel {
                // UIKit's `.minimal` drops `backBarButtonItem.accessibilityLabel` and reads "Back" on iOS 26+; an
                // empty-title `backBarButtonItem` renders the same round arrow-only button while keeping VoiceOver's
                // custom label.
                item.backButtonDisplayMode = .default
                item.backButtonTitle = ""
                let back = UIBarButtonItem(title: "", style: .plain, target: nil, action: nil)
                back.accessibilityLabel = backAccessibilityLabel
                item.backBarButtonItem = back
                appliedBarButtonItem = back
            } else {
                item.backButtonDisplayMode = backDisplayMode
                item.backButtonTitle = backTitle
                if let backAccessibilityLabel {
                    let back = UIBarButtonItem(title: backTitle, style: .plain, target: nil, action: nil)
                    back.accessibilityLabel = backAccessibilityLabel
                    item.backBarButtonItem = back
                    appliedBarButtonItem = back
                } else {
                    item.backBarButtonItem = nil
                    appliedBarButtonItem = nil
                }
            }
            appliedItem = item
        }

        /// Restores the screen below once this screen is popped, so sibling pushes (such as Settings) keep the default
        /// back button.
        private func restore() {
            guard let item = appliedItem else { return }
            if appliedBarButtonItem == nil || item.backBarButtonItem === appliedBarButtonItem {
                item.backButtonDisplayMode = .default
                item.backButtonTitle = nil
                item.backBarButtonItem = nil
            }
            appliedItem = nil
            appliedBarButtonItem = nil
        }
    }
}
