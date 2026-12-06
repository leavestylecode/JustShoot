@preconcurrency import AVFoundation
@preconcurrency import CoreVideo
import os

/// One instance belongs to one LiDAR camera graph. Torch operations and lease
/// ownership stay on the hardware queue. The depth callback only retains the newest frame.
final class CameraFillLight: NSObject, AVCaptureDepthDataOutputDelegate, @unchecked Sendable {
    struct Configuration: Sendable {
        let device: AVCaptureDevice
        let video: AVCaptureDevice.Format
        let depth: AVCaptureDevice.Format
    }

    private struct DepthFrame: @unchecked Sendable {
        let buffer: CVPixelBuffer
        let receivedAt: TimeInterval
    }

    private struct TorchLease {
        let id: Int64
        let point: CGPoint
        let trace: DiagnosticTrace
        var level: Float
        var changedAt: TimeInterval
    }

    let configuration: Configuration
    private let output = AVCaptureDepthDataOutput()
    private let depthQueue = DispatchQueue(label: "camera.fill-light.depth", qos: .utility)
    private let latestDepth = OSAllocatedUnfairLock<DepthFrame?>(initialState: nil)
    private var lease: TorchLease?

    init(configuration: Configuration) {
        self.configuration = configuration
    }

    static func configuration() -> Configuration? {
        guard let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back),
              device.hasTorch else { return nil }
        // Use the 4:3 photo format validated with the LiDAR RGB and depth streams.
        for video in device.formats.reversed()
            where video.formatDescription.dimensions.width == 4032
                && video.formatDescription.dimensions.height == 3024
                && video.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
            let delivery = CameraCapturePolicy.photoDelivery(from: video.supportedMaxPhotoDimensions,
                deferredDeliverySupported: true, photosAuthorized: true, mode: .quality)
            guard delivery.dimensions != nil, !delivery.deferred else { continue }
            let formats = video.supportedDepthDataFormats
            if let depth = formats.first(where: { $0.formatDescription.mediaSubType.rawValue == kCVPixelFormatType_DepthFloat32 })
                ?? formats.first(where: { $0.formatDescription.mediaSubType.rawValue == kCVPixelFormatType_DepthFloat16 }) {
                return Configuration(device: device, video: video, depth: depth)
            }
        }
        return nil
    }

    /// Install with the session stopped and in a configuration transaction.
    func install(in session: AVCaptureSession) -> Bool {
        let device = configuration.device
        guard device.activeFormat === configuration.video, session.canAddOutput(output) else { return false }
        do {
            try device.lockForConfiguration()
            device.activeDepthDataFormat = configuration.depth
            if configuration.depth.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 10 && $0.maxFrameRate >= 10 }) {
                device.activeDepthDataMinFrameDuration = CMTime(value: 1, timescale: 10)
            }
            device.unlockForConfiguration()
        } catch { return false }
        output.isFilteringEnabled = true
        session.addOutput(output)
        output.setDelegate(self, callbackQueue: depthQueue)
        return true
    }

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didOutput depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection) {
        guard depthData.depthDataAccuracy == .absolute,
              connection.videoRotationAngle == 0, !connection.isVideoMirrored else {
            latestDepth.withLock { $0 = nil }
            return
        }
        latestDepth.withLock {
            $0 = DepthFrame(buffer: depthData.depthDataMap, receivedAt: ProcessInfo.processInfo.systemUptime)
        }
    }

    func depthDataOutput(_ output: AVCaptureDepthDataOutput, didDrop depthData: AVDepthData,
                         timestamp: CMTime, connection: AVCaptureConnection, reason: AVCaptureOutput.DataDroppedReason) {
        latestDepth.withLock { $0 = nil }
    }

    func begin(id: Int64, point: CGPoint, trace: DiagnosticTrace) -> Bool {
        let device = configuration.device
        let pressure = device.systemPressureState.level
        guard lease == nil, device.torchMode == .off, device.isTorchAvailable,
              device.isTorchModeSupported(.on), device.exposureMode == .continuousAutoExposure,
              abs(device.videoZoomFactor - 1) < 0.001, pressure == .nominal || pressure == .fair else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let distance = latestDepth.withLock { $0 }.flatMap { frame in
            now - frame.receivedAt <= CameraFillLightPolicy.depthFreshness
                ? Self.distance(in: frame.buffer, at: point) : nil
        }
        let level = CameraFillLightPolicy.level(distance: distance)
        guard setTorch(level, trace: trace) else { return false }
        lease = TorchLease(id: id, point: point, trace: trace, level: level,
            changedAt: ProcessInfo.processInfo.systemUptime)
        trace.event("capture_fill_light_started", "av_id=\(id) distance_m=\(distance.map { String(format: "%.3f", $0) } ?? "unknown") level=\(level)")
        CameraManager.hardwareQueue.asyncAfter(deadline: .now() + CameraFillLightPolicy.maximumHold) { [weak self] in
            self?.end(id: id)
        }
        return true
    }

    func isReadyForCapture(id: Int64) -> Bool {
        guard let lease, lease.id != id else { return true }
        end(id: lease.id, retries: 0)
        return self.lease == nil
    }

    func isLit(id: Int64) -> Bool {
        lease?.id == id && configuration.device.torchMode == .on && configuration.device.torchLevel > 0
    }

    func reduceHighlights(id: Int64, frame: CVPixelBuffer, receivedAt: TimeInterval) -> Bool {
        guard var lease, lease.id == id, receivedAt > lease.changedAt,
              ProcessInfo.processInfo.systemUptime - receivedAt < 0.25,
              let highlights = Self.highlightFraction(in: frame, at: lease.point) else { return false }
        let reduced = CameraFillLightPolicy.reducedLevel(lease.level, highlightFraction: highlights)
        guard reduced < lease.level, setTorch(reduced, trace: lease.trace) else { return false }
        lease.trace.event("capture_fill_light_reduced", "av_id=\(id) level=\(reduced) highlights=\(highlights)")
        lease.level = reduced
        lease.changedAt = ProcessInfo.processInfo.systemUptime
        self.lease = lease
        return true
    }

    func end(id: Int64, retries: Int = 2) {
        guard let lease, lease.id == id else { return }
        if configuration.device.torchMode == .off || setTorch(0, trace: lease.trace) {
            self.lease = nil
            lease.trace.event("capture_fill_light_ended", "av_id=\(id)")
        } else if retries > 0 {
            CameraManager.hardwareQueue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                self?.end(id: id, retries: retries - 1)
            }
        }
    }

    func reset() {
        latestDepth.withLock { $0 = nil }
        if let id = lease?.id { end(id: id) }
    }

    func detach() {
        reset()
        output.setDelegate(nil, callbackQueue: nil)
    }

    private func setTorch(_ level: Float, trace: DiagnosticTrace) -> Bool {
        let device = configuration.device
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if level > 0 {
                try device.setTorchModeOn(level: level)
            } else {
                device.torchMode = .off
            }
            return true
        } catch {
            trace.event("capture_fill_light_device_error", Diagnostics.errorFields(error))
            return false
        }
    }

    private static func distance(in buffer: CVPixelBuffer, at point: CGPoint) -> Float? {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == kCVPixelFormatType_DepthFloat32 || format == kCVPixelFormatType_DepthFloat16,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let region = region(in: buffer, around: point) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var samples: [Float] = []
        samples.reserveCapacity(region.x.count * region.y.count)
        for y in region.y {
            let row = base.advanced(by: y * stride)
            if format == kCVPixelFormatType_DepthFloat32 {
                let pixels = row.assumingMemoryBound(to: Float.self)
                for x in region.x { samples.append(pixels[x]) }
            } else {
                let pixels = row.assumingMemoryBound(to: UInt16.self)
                for x in region.x { samples.append(Float(Float16(bitPattern: pixels[x]))) }
            }
        }
        return CameraFillLightPolicy.distance(from: samples, expectedCount: region.x.count * region.y.count)
    }

    private static func highlightFraction(in buffer: CVPixelBuffer, at point: CGPoint) -> Double? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let region = region(in: buffer, around: point) else { return nil }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        var count = 0
        var highlights = 0
        for y in stride(from: region.y.lowerBound, to: region.y.upperBound, by: 4) {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: region.x.lowerBound * 4, to: region.x.upperBound * 4, by: 16) {
                if min(row[x], row[x + 1], row[x + 2]) >= 245 { highlights += 1 }
                count += 1
            }
        }
        return Double(highlights) / Double(count)
    }

    private static func region(in buffer: CVPixelBuffer, around point: CGPoint) -> (x: Range<Int>, y: Range<Int>)? {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 12, height >= 12, width * 3 == height * 4,
              (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        let half = max(2, height / 30)
        let x = min(width - 1, Int(point.x * CGFloat(width)))
        let y = min(height - 1, Int(point.y * CGFloat(height)))
        return (max(0, x - half)..<min(width, x + half + 1),
                max(0, y - half)..<min(height, y + half + 1))
    }
}
