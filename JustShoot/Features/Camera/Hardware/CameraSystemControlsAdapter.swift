@preconcurrency import AVFoundation
import Foundation
import os

/// The manager never stores an iOS 18 control type on its iOS 17 path.
@MainActor
protocol CameraSystemControls: AnyObject, Sendable {
    nonisolated func install(in session: AVCaptureSession, device: AVCaptureDevice,
                            focalInfo: DeviceFocalInfo, initialFocal: FocalLengthOption)
    func setEnabled(_ enabled: Bool)
    func selectFocalLength(_ option: FocalLengthOption)
    func invalidate()
}

@available(iOS 18.0, *)
@MainActor
final class CameraSystemControlsAdapter: NSObject, CameraSystemControls, AVCaptureSessionControlsDelegate {
    private struct InstalledControls: @unchecked Sendable {
        let picker: AVCaptureIndexPicker?
        let slider: AVCaptureSystemExposureBiasSlider?
        let focalOptions: [FocalLengthOption]
    }

    nonisolated private static let delegateQueue = DispatchQueue(label: "camera.controls.delegate")
    private let trace: DiagnosticTrace
    private let hardwareQueue: DispatchQueue
    private let onFocalLength: @MainActor @Sendable (FocalLengthOption) -> Void
    private let onExposure: @MainActor @Sendable (Float) -> Void
    private var state = CameraSystemControlsState()
    private let invalidated = OSAllocatedUnfairLock(initialState: false)
    private let installation = OSAllocatedUnfairLock<InstalledControls?>(initialState: nil)

    init(trace: DiagnosticTrace, hardwareQueue: DispatchQueue,
         onFocalLength: @escaping @MainActor @Sendable (FocalLengthOption) -> Void,
         onExposure: @escaping @MainActor @Sendable (Float) -> Void) {
        self.trace = trace
        self.hardwareQueue = hardwareQueue
        self.onFocalLength = onFocalLength
        self.onExposure = onExposure
        super.init()
        _ = state.updateEnabled(false)
    }

    nonisolated func install(in session: AVCaptureSession, device: AVCaptureDevice,
                            focalInfo: DeviceFocalInfo, initialFocal: FocalLengthOption) {
        dispatchPrecondition(condition: .onQueue(hardwareQueue))
        guard !invalidated.withLock({ $0 }), session.supportsControls else { return }
        let timer = trace.span("session_camera_controls_install")
        defer { timer.end() }
        let options = focalInfo.options
        let picker = AVCaptureIndexPicker(String(localized: "Focal length"),
            symbolName: "camera.metering.spot", localizedIndexTitles: options.map { "\($0.label)mm" })
        // AVFoundation requires selectedIndex writes on the picker's action queue.
        picker.setActionQueue(hardwareQueue) { [weak self] index in
            Task { @MainActor [weak self] in
                guard let self, self.state.isActive, self.state.isEnabled == true,
                      options.indices.contains(index) else { return }
                self.onFocalLength(options[index])
            }
        }
        let selectedIndex = options.firstIndex(of: initialFocal) ?? options.firstIndex(of: focalInfo.defaultOption)
        if let selectedIndex { picker.selectedIndex = selectedIndex }
        let slider = AVCaptureSystemExposureBiasSlider(device: device) { [weak self] bias in
            guard let self, self.state.isActive, self.state.isEnabled == true, bias.isFinite else { return }
            self.onExposure(bias)
        }
        picker.isEnabled = false
        slider.isEnabled = false
        let addPicker = session.canAddControl(picker)
        if addPicker { trace.measure("session_camera_control_add_focal") { session.addControl(picker) } }
        let addSlider = session.canAddControl(slider)
        if addSlider { trace.measure("session_camera_control_add_exposure") { session.addControl(slider) } }
        trace.measure("session_camera_controls_delegate_install") { session.setControlsDelegate(self, queue: Self.delegateQueue) }
        trace.event("camera_controls_installed", "picker=\(addPicker) exposure=\(addSlider)")
        installation.withLock {
            $0 = InstalledControls(picker: addPicker ? picker : nil, slider: addSlider ? slider : nil,
                focalOptions: options)
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard state.updateEnabled(enabled) else { return }
        hardwareQueue.async { [weak self] in
            guard let self, !self.invalidated.withLock({ $0 }),
                  let controls = self.installation.withLock({ $0 }) else { return }
            let update = self.trace.span("session_camera_controls_enabled", "enabled=\(enabled)")
            controls.picker?.isEnabled = enabled
            controls.slider?.isEnabled = enabled
            update.end()
        }
    }

    func selectFocalLength(_ option: FocalLengthOption) {
        guard state.isActive else { return }
        hardwareQueue.async { [weak self] in
            guard let self, !self.invalidated.withLock({ $0 }),
                  let controls = self.installation.withLock({ $0 }),
                  let picker = controls.picker,
                  let index = controls.focalOptions.firstIndex(of: option),
                  picker.selectedIndex != index else { return }
            picker.selectedIndex = index
        }
    }

    func invalidate() {
        state.invalidate()
        invalidated.withLock { $0 = true }
        // The manager detaches the delegate and removes controls on its hardware queue.
    }

    nonisolated func sessionControlsDidBecomeActive(_ session: AVCaptureSession) {
        trace.event("camera_controls_active")
    }

    nonisolated func sessionControlsWillEnterFullscreenAppearance(_ session: AVCaptureSession) {
        trace.event("camera_controls_fullscreen_enter")
    }

    nonisolated func sessionControlsWillExitFullscreenAppearance(_ session: AVCaptureSession) {
        trace.event("camera_controls_fullscreen_exit")
    }

    nonisolated func sessionControlsDidBecomeInactive(_ session: AVCaptureSession) {
        trace.event("camera_controls_inactive")
    }
}
