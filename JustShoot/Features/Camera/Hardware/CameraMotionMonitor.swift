import CoreMotion
import UIKit
import os

/// Opening or closing the camera should never wait on the motion daemon.
final class CameraMotionMonitor: @unchecked Sendable {
    private static let lifecycleQueue = DispatchQueue(label: "camera.motion.lifecycle", qos: .userInitiated)
    private static let deliveryQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "camera.motion.delivery"
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private let revision = OSAllocatedUnfairLock(initialState: UInt64.zero)
    private var manager: CMMotionManager?

    func start(trace: DiagnosticTrace, onOrientation: @escaping @MainActor @Sendable (UIDeviceOrientation) -> Void) {
        let requested = nextRevision()
        Self.lifecycleQueue.async {
            guard self.isCurrent(requested) else { return }
            trace.measure("camera_motion_start") {
                self.install(requested, onOrientation: onOrientation)
            }
        }
    }

    private func install(_ requested: UInt64,
                         onOrientation: @escaping @MainActor @Sendable (UIDeviceOrientation) -> Void) {
        let manager = self.manager ?? CMMotionManager()
        self.manager = manager
        if manager.isAccelerometerActive { manager.stopAccelerometerUpdates() }
        guard manager.isAccelerometerAvailable, isCurrent(requested) else { return }
        manager.accelerometerUpdateInterval = 0.2
        manager.startAccelerometerUpdates(to: Self.deliveryQueue) { [weak self] data, _ in
            guard let self, let acceleration = data?.acceleration, self.isCurrent(requested) else { return }
            let x = abs(acceleration.x)
            let y = abs(acceleration.y)
            guard max(x, y) > 0.5, max(x, y) > abs(acceleration.z) else { return }
            let orientation: UIDeviceOrientation = y > x
                ? (acceleration.y < 0 ? .portrait : .portraitUpsideDown)
                : (acceleration.x > 0 ? .landscapeRight : .landscapeLeft)
            Task { @MainActor in
                guard self.isCurrent(requested) else { return }
                onOrientation(orientation)
            }
        }
    }

    func stop() {
        _ = nextRevision()
        Self.lifecycleQueue.async {
            self.manager?.stopAccelerometerUpdates()
            self.manager = nil
        }
    }

    private func nextRevision() -> UInt64 {
        revision.withLock {
            $0 &+= 1
            return $0
        }
    }

    private func isCurrent(_ requested: UInt64) -> Bool {
        revision.withLock { $0 == requested }
    }
}
