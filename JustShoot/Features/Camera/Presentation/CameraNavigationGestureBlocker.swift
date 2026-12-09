import SwiftUI
import UIKit

extension View {
    /// Zoom transitions install their own interactive dismissal gestures, beyond
    /// UINavigationController's edge/content pans. Use the standard transition
    /// and block those pans together so only the camera's Back button exits.
    func cameraButtonOnlyNavigation(showsToolbar: Bool = false, onInterfaceOrientation: ((UIInterfaceOrientation) -> Void)? = nil) -> some View {
        standardCameraTransition()
            .navigationBarBackButtonHidden(true)
            .toolbar(showsToolbar ? .visible : .hidden, for: .navigationBar)
            .background(CameraNavigationGestureBlocker(onInterfaceOrientation: onInterfaceOrientation))
    }
}

extension EnvironmentValues {
    @Entry var cameraPresentation: Binding<Bool>? = nil
}

struct CameraBackButton: View {
    @Environment(\.cameraPresentation) private var cameraPresentation
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var hitSize: CGFloat = 44
    var inToolbar = false

    private func goBack() {
        if let cameraPresentation { cameraPresentation.wrappedValue = false } else { dismiss() }
    }

    var body: some View {
        if inToolbar {
            Button("Back", systemImage: "chevron.backward", action: goBack)
                .accessibilityIdentifier("camera.back")
        } else {
            overlayButton
        }
    }

    private var overlayButton: some View {
        Button(action: goBack) {
            NavigationBackLabel(interactive: true)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(CameraPalette.foreground(for: colorScheme))
        .accessibilityIdentifier("camera.back")
        .accessibilityLabel("Back")
    }
}

/// Keep viewfinder adjustments from starting either native navigation-back pan.
/// The camera's explicit Back action still pops normally; other pages regain
/// the recognizers' original state when this controller disappears.
struct CameraNavigationGestureBlocker: UIViewControllerRepresentable {
    var onInterfaceOrientation: ((UIInterfaceOrientation) -> Void)?

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onInterfaceOrientation = onInterfaceOrientation
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onInterfaceOrientation = onInterfaceOrientation
        controller.disableIfVisible()
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.restore()
    }

    final class Controller: UIViewController {
        var onInterfaceOrientation: ((UIInterfaceOrientation) -> Void)?
        private var lastReportedOrientation: UIInterfaceOrientation = .unknown
        private var isVisible = false
        private var savedStates: [(recognizer: UIGestureRecognizer, isEnabled: Bool)] = []

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            isVisible = true
            disableIfVisible()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            disableIfVisible()
            reportInterfaceOrientation()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            reportInterfaceOrientation()
        }

        private func reportInterfaceOrientation() {
            guard let orientation = view.window?.windowScene?.effectiveGeometry.interfaceOrientation,
                  orientation != .unknown, lastReportedOrientation != orientation else { return }
            lastReportedOrientation = orientation
            // Layout can run inside a SwiftUI update.
            Task { @MainActor [weak self] in
                guard let self, self.lastReportedOrientation == orientation, self.view.window != nil else { return }
                self.onInterfaceOrientation?(orientation)
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            restore()
        }

        func disableIfVisible() {
            guard isVisible, let navigationController else { return }
            var recognizers = [navigationController.interactivePopGestureRecognizer].compactMap { $0 }
            if #available(iOS 26.0, *), let content = navigationController.interactiveContentPopGestureRecognizer {
                recognizers.append(content)
            }
            for recognizer in recognizers {
                if !savedStates.contains(where: { $0.recognizer === recognizer }) {
                    savedStates.append((recognizer, recognizer.isEnabled))
                }
                recognizer.isEnabled = false
            }
        }

        func restore() {
            isVisible = false
            for state in savedStates { state.recognizer.isEnabled = state.isEnabled }
            savedStates.removeAll()
        }
    }
}
