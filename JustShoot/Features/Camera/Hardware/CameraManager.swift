import Combine
@preconcurrency import AVFoundation
@preconcurrency import CoreVideo
import CoreLocation
import UIKit
import os

// MARK: - 相机管理器
//
// MainActor owns UI/delegate state. The serial hardware queue owns device/session changes;
// CameraCaptureAdmission freezes one exposure across storage reservation and native capture.
// Pure policies, lens admission, Metal preview, and device diagnostics live in separate files.

@MainActor
final class CameraManager: NSObject, ObservableObject {

    nonisolated let diagnostics: DiagnosticTrace
    nonisolated let flowDiagnostics: CameraFlowDiagnostics
    nonisolated var diagnosticGeneration: UInt64 { sessionIntent.withLock { $0.generation } }
    /// Explicit navigation/background changes suppress old alerts; runtime restarts do not.
    private(set) var captureFeedbackGeneration: UInt64 = 0

    // MARK: 1. 存储属性

    /// 虚拟设备 AVCaptureSession（iOS 26 推荐架构）：以 .builtInTripleCamera 等虚拟设备作为
    /// 单一 input；切焦距 = 把 videoZoomFactor ramp 到目标 + `.restricted` 切换策略 — 系统在内部
    /// 按 zoom 做硬件级 constituent crossfade（能切长焦就切、近物/暗光裁主摄），预览不黑屏，无需 bridgeImage。
    // Create the graph on the hardware queue after permission and device discovery.
    // The same queue owns graph mutation and session start/stop.
    private struct CaptureGraph: @unchecked Sendable {
        let session = AVCaptureSession()
        let photo = AVCapturePhotoOutput()
        let video = AVCaptureVideoDataOutput()
        let audio = AVCaptureAudioDataOutput()
        let fillLight: CameraFillLight?
    }
    private let captureGraph = OSAllocatedUnfairLock<CaptureGraph?>(initialState: nil)
    private var graph: CaptureGraph? { captureGraph.withLock { $0 } }
    var session: AVCaptureSession? { graph?.session }

    nonisolated private func takeCaptureGraph() -> CaptureGraph? {
        captureGraph.withLock {
            let previous = $0
            $0 = nil
            return previous
        }
    }
    nonisolated private let shutterAudio = CameraShutterAudio()
    private var shutterSoundMode = ShutterSoundMode.automatic

    func setShutterSound(_ mode: ShutterSoundMode) {
        shutterSoundMode = mode
        sessionQueue.async { [shutterAudio] in shutterAudio.setMode(mode) }
    }
    /// 当前 session 的虚拟（或物理）设备 input —— 整个生命周期只 add 一次，不 swap。
    private var currentVideoInput: AVCaptureDeviceInput?
    /// 当前 video 设备（虚拟或物理）。focus / exposure / zoom 都打在它身上；
    /// constituent 切换由系统在内部完成，对外仍是同一个 device 实例。
    private var videoCaptureDevice: AVCaptureDevice? { currentVideoInput?.device }
    nonisolated private let livePhotoBuffer = LivePhotoRollingBuffer()
    private var usesPreviewProxyBuffers = true
    private let previewQueue = DispatchQueue(label: "preview.lut.queue")
    /// 专用会话队列（AVCaptureSession 操作必须在同一串行队列）
    nonisolated static let hardwareQueue = DispatchQueue(label: "camera.hardware.queue", qos: .userInitiated)
    private let sessionQueue = CameraManager.hardwareQueue
    private let sessionIntent = OSAllocatedUnfairLock(initialState: CameraSessionIntent())
    private let captureAdmission = OSAllocatedUnfairLock(initialState: CameraCaptureAdmission())
    private var isCameraVisible = false

    nonisolated let previewFrames = CameraPreviewFrameStore()

    /// 切焦距时用于丢弃过时回调的单调递增 token（用户快速来回点档位时旧任务不会把
    /// 新档位的 lock 撤掉）。
    private var applyFocalToken: UInt64 = 0
    /// The hardware queue checks the newest request independently of the main-actor settle task.
    private let latestFocalRequest = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    /// 镜头切换的稳定轮询 task：beginLensSwitch 启动，每 ~30ms evaluateLensSettle 一次，直到
    /// 镜头到位 + grace 走完（finishLensSwitch），或 maxWait 兜底超时。新一次 beginLensSwitch 取消旧的。
    private var lensSettleTask: Task<Void, Never>?
    private var lensSettleDeadline: TimeInterval?
    private var framingSettledAt: TimeInterval?
    private let lensSourceStability = OSAllocatedUnfairLock(initialState: CameraLensCaptureGate.SourceStability())
    private var lastTeleLockAttempt: CameraLensCaptureGate.RequestStamp?

    /// The attached window sets preview and focus geometry. Native capture uses physical orientation.
    @Published private(set) var previewInterfaceOrientation: UIInterfaceOrientation = .portrait
    var previewRotationAngle: CGFloat { CGFloat(CameraOrientationPolicy.previewRotation(for: previewInterfaceOrientation)) * 90 }
    var previewAspectRatio: CGFloat { CameraOrientationPolicy.previewAspect(for: previewInterfaceOrientation) }
    var controlsOrientation: UIDeviceOrientation {
        CameraOrientationPolicy.controlsOrientation(device: currentDeviceOrientation, interface: previewInterfaceOrientation)
    }

    /// 一次拍照在途的全部状态打包成单一值对象——取代旧的 photoDataHandler /
    /// exposureCompleteHandler / willCaptureHandler 等分散 optional。
    /// capturePhoto 入口创建、issueCapturePhoto 按 settings.uniqueID 登记进 inFlightCaptures，
    /// deliverCaptureIfReady 消费。每个 closure 只被对应 delegate 触发一次（AVF 保证每个 delegate
    /// 每次 capture 调一次）。
    ///   - onData          : 完整交付（非 live：静态图；live：静态图 + 配对视频）就绪后回调恰好一次
    ///                       **这是后处理的启动信号，不是快门放开信号。**
    ///   - onShutterReady  : 静态图已持久化时回调恰好一次——CameraView 据此放开
    ///                       快门让用户拍下一张。**与 onData 解耦**：live 时静态图 ~300ms 就到，而
    ///                       配对视频要等 ~1.5s 环形缓冲；快门只需等前者，视频交给后台后处理。
    ///   - onWillCapture   : 主曝光起始帧，触发取景器快门动效。
    ///   - onExposureComplete: 曝光完成后发布本次胶片预览。
    ///   - onFinalStill    : deferred 交付的晚到 24MP 成片——request 已在代理图时交付移除，
    ///                       成片经期望表转发给持久层竞速，替代 PhotoKit 全尺寸回读。
    private struct CaptureRequest {
        let admission: CameraCaptureAdmission.Token
        let trace: DiagnosticTrace
        let onData: (Result<CaptureResult, CameraCaptureFailure>) -> Void
        let onShutterReady: () -> Void
        let onStillCaptured: (@MainActor (CaptureStill) async -> Void)?
        let onFinalStill: ((Data) -> Void)?
        let soundMode: ShutterSoundMode
        let onWillCapture: ((TimeInterval) -> Void)?
        let onExposureComplete: ((TimeInterval) -> Void)?
        /// 本次拍照是否要求 Live Photo。true 时 onData 要等
        /// 静态图 + 动态视频两个交付物都到齐（或 didFinishCaptureFor 终结兜底）才回调一次。
        let expectsLiveMovie: Bool
        let rawFormat: CameraRAWFormat?
        let hdr: Bool
        var previewSourceRevision: UInt64? = nil
        // —— 两个异步交付物的累积状态（仅 @MainActor 读写）——
        var stillArrived = false
        var stillData: Data?
        var deferredPhoto: DeferredPhotoState?
        var movieArrived = false
        var movieURL: URL?
        var photoDisplayTime: CMTime = .invalid
        /// onShutterReady / onData 各自只触发一次的幂等守卫（多个 delegate 回调会重入 deliver）。
        var shutterReleased = false
        var resultDelivered = false
        var terminalReceived = false
        var failure: CameraCaptureFailure?
        var stillCheckpointed = false
        var isCheckpointingStill = false
        var pendingMovieURL: URL?
        var includesLiveAudio = false
        var movieTask: Task<Void, Never>?
    }

    /// Immutable AVFoundation arguments retained while a late source change delays invocation.
    private struct NativeCaptureInvocation: @unchecked Sendable {
        let output: AVCapturePhotoOutput
        let settings: AVCapturePhotoSettings
        let soundMode: ShutterSoundMode
        let admission: CameraCaptureAdmission.Token
        let trace: DiagnosticTrace
        let rotationAngle: CGFloat?
        let expectsLiveMovie: Bool
        let rawFormat: CameraRAWFormat?
        let hdr: Bool
        let previewSourceRevision: UInt64?
        let enqueuedAt: TimeInterval
        let fillLight: CameraFillLight?
    }

    private enum FillLightStage: Sendable {
        case initial, metering, reduced
    }
    /// 在途拍照按 `settings.uniqueID` 分桶——取代旧的单槽 `inFlightCapture?`。分桶后多张拍照可重叠：
    /// 静态图就绪即放开快门，上一张还在等 ~1.5s 配对视频时用户已能按下一张，新旧 capture 各自独立、
    /// 互不覆盖。delegate 回调用 `resolvedSettings.uniqueID` 精确定位到对应 request。
    private var inFlightCaptures: [Int64: CaptureRequest] = [:]
    /// Deferred 成片的转发期望表：request 交付移除时登记，晚到的 didFinishProcessingPhoto 据此转发。
    private let deferredFinalExpectations = DeferredFinalExpectations()
    private let livePairIdentifiers = OSAllocatedUnfairLock<[Int64: UUID]>(initialState: [:])
    private struct CaptureDelegateContext: Sendable {
        let trace: DiagnosticTrace
        var audio: (mode: ShutterSoundMode, generation: UInt64)?
    }

    private let captureDelegateContexts = OSAllocatedUnfairLock<[Int64: CaptureDelegateContext]>(initialState: [:])
    @Published var flashMode: FlashMode = .off
    // The renderer and capture recipe pull the latest reading. A metering
    // update does not change the controls or rebuild the SwiftUI page.
    private(set) var automaticWhiteBalanceReading: CameraWhiteBalanceReading?
    private var whiteBalanceReadingObservation: NSKeyValueObservation?
    private let whiteBalanceReadingGate = OSAllocatedUnfairLock(initialState: WhiteBalanceReadingGate())
    /// Keep support and actual session enablement separate. Neither changes the saved user preference.
    @Published private(set) var livePhotoCaptureState = LivePhotoCaptureState(supported: false, enabled: false)
    @Published private(set) var rawCaptureFormat: CameraRAWFormat?
    @Published private(set) var usesDeferredPhotoDelivery = false
    private var photoCaptureModeDesired: PhotoCaptureMode = .quality
    private var livePhotoCaptureDesired: Bool { photoCaptureModeDesired == .livePhoto }
    private var photoDeliveryConfigurationPending = false
    private var photoDeliveryReconciliationPending = false
    private var rawFormatsObservation: NSKeyValueObservation?

    // MARK: Live Photo audio

    private var livePhotoAudio = LivePhotoAudioPolicy.disabled
    private var liveMicrophoneAttached = false
    private var includesLiveAudio: Bool { livePhotoAudio == .microphone && liveMicrophoneAttached }
    private var audioReconciliationPending = false
    private var audioPermissionRequestPending = false
    /// 相机据此提供权限恢复入口，仍可拍摄静音 Live Photo。
    @Published private(set) var microphonePermissionDenied = false

    // 震动反馈（预创建复用，减少首次延迟）
    let hapticLight = UIImpactFeedbackGenerator(style: .light)
    let hapticMedium = UIImpactFeedbackGenerator(style: .medium)
    let hapticSoft = UIImpactFeedbackGenerator(style: .soft)

    // 等效焦距
    @Published var currentFocalLength: FocalLengthOption = FocalLengthOption(35)
    @Published var focalInfo: DeviceFocalInfo = .placeholder
    /// 当前 zoom factor。镜头 ramp 期间被 KVO 每帧写入，UI 不直接读 —— 故意不 @Published,
    /// 避免每帧触发 SwiftUI 全 body 重算（一次跨档 ramp 能让 CameraView body 重算 30+ 次，
    /// 把主线程交给 SwiftUI 而非预览渲染）。
    var currentZoomFactor: CGFloat = 1.0
    /// 当前实际激活的物理 constituent（KVO 自虚拟设备 activePrimaryConstituentDevice）。
    /// 仅用于 log，UI 不读。
    private var activeConstituentName: String = ""
    /// 切镜头的目标终态——「就绪」判定的唯一依据。nil = 没有进行中的切换（已稳定）。
    /// 取代旧的 isLensTransitioning(Bool) + expectedConstituent(device)：旧设计把「是否在切换」
    /// 和「切到哪」分开存，且由 3 条 markLensSettled 路径各自翻转，任一条漏判一个条件
    /// （如 isRampingVideoZoom）就会过早放行 capture，出片落在过冲 zoom 上 → EXIF 焦段偏。
    /// 现在「是否到位」完全派生自设备真值（lensIsOnTarget），KVO/轮询只触发重新评估、不翻转状态——
    /// 漏条件这一整类 bug 结构性消失。不 @Published（避免无谓的 SwiftUI 重算），仅供 capture 闸门读。
    private var lensCaptureGate = CameraLensCaptureGate()
    @Published private(set) var lensSwitchFailed = false
    private var zoomObservation: NSKeyValueObservation?
    private var constituentObservation: NSKeyValueObservation?
    /// 活跃 constituent 的区间上限（预览代理流取景钳制点，ExtendedPreviewZoom 的分母）。
    /// 未知（.greatestFiniteMagnitude）时禁用扩展裁切，行为与原始流一致。
    /// 仅是 KVO 侧最新值（日志用）；渲染实际使用 cropCeilingSync 里**帧对齐后**的值。
    private var activeConstituentZoomCeiling: CGFloat = .greatestFiniteMagnitude
    /// 上限→裁切的帧对齐状态机：KVO 只登记，帧流断裂（镜头切换停帧）处才换渲染侧上限，
    /// 否则旧镜头帧拿到新上限算出的裁切会取景跳变（预览闪烁）。
    private let cropCeilingSync = OSAllocatedUnfairLock(initialState: PreviewCropCeilingSynchronizer())
    /// 设备真值 zoom（KVO 每次写入）——扩展裁切的分子。不复用 currentZoomFactor：
    /// UI 可能乐观写目标值，ramp 跨越钳制点的瞬间会把裁切瞬间拉满。
    private var lastObservedDeviceZoom: CGFloat = 1.0
    private var systemControls: (any CameraSystemControls)?

    // 位置管理器
    private lazy var locationProvider = CameraLocationProvider { [weak self] denied in
        self?.setLocationDenied(denied)
    }

    // iOS 18 方向管理（每次 swap 后重建 RotationCoordinator）
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    /// KVO 监听 coordinator 的 horizon-level 角度。RotationCoordinator 初始值是 0，等运动数据
    /// 到位后才异步收敛——光在 configureAndStartSession 末尾同步读一次，会把错误角度写进 photo
    /// connection（用户横屏入页时，photoOutput.videoRotationAngle 会被钉死成默认值，出片永远是
    /// 错向）。Apple 在 RotationCoordinator 文档里就推荐 KVO 联动，每次值变就 reapply。
    private var captureRotationObservation: NSKeyValueObservation?
    /// Physical orientation is independent of the window. Controls compensate only for
    /// the difference, so an already rotated iPad interface is not rotated twice.
    @Published var currentDeviceOrientation: UIDeviceOrientation = .portrait
    /// 直接读重力向量做方向判定。系统旋转锁开启时 UIDevice.orientationDidChange 会被节流甚至不发出，
    /// CMMotionManager 不受锁影响，与 iPhone Camera 保持一致——永远响应物理方向。
    private let motionMonitor = CameraMotionMonitor()
    private var subjectAreaObserver: (any NSObjectProtocol)?
    private var sessionInterruptionObserver: (any NSObjectProtocol)?
    private var sessionInterruptionEndedObserver: (any NSObjectProtocol)?
    private var sessionRuntimeErrorObserver: (any NSObjectProtocol)?
    /// session 是否已完成首次配置；区分"冷启动需要 configureAndStartSession"与"前台返回只 startRunning"
    private var sessionConfigured: Bool = false
    /// 当前 session 周期是否已收到首帧。与 sessionConfigured + lensCaptureGate 共同决定 UI ready。
    private var hasReceivedPreviewFrame = false
    private var sessionInterrupted: Bool { sessionIntent.withLock { $0.isInterrupted } }

    // 权限状态
    @Published private(set) var readiness: CameraReadiness = .idle
    private(set) var entryPreparation = CameraEntryPreparation()
    private lazy var entryCoordinator = CameraEntryCoordinator(diagnostics: diagnostics,
        isCurrentGeneration: { [weak self] generation in
            guard let self else { return false }
            return self.isCameraVisible && self.sessionIntent.withLock { $0.permitsStart(generation) }
        }, readinessSnapshot: { [weak self] in
            guard let self else { return .init() }
            return .init(session: self.readiness == .ready, preview: self.hasReceivedPreviewFrame,
                capture: self.readiness == .ready && self.isReadyToCapture, countsTime: UIApplication.shared.applicationState == .active
                    && self.readiness != .requestingPermission && !self.audioPermissionRequestPending)
        }, stateChanged: { [weak self] next in
            guard let self else { return }
            if !next.hasSameVisibleState(as: self.entryPreparation) {
                self.objectWillChange.send()
            }
            self.entryPreparation = next
            self.updateCaptureControls()
        })
    @Published var cameraPermissionDenied: Bool = false
    /// 定位权限被拒绝或受限时，UI 显示「位置已关闭」提示
    @Published var locationPermissionDenied: Bool = false

    private var focusHoldTimer: Timer?
    private let tapFocusHoldDuration: TimeInterval = 3.0
    private var focusObservation: NSKeyValueObservation?
    private var pressureObservation: NSKeyValueObservation?
    /// 进入相机时启动 session 的任务句柄；离开时取消，避免在 sessionQueue 上做完整 startRunning 后又被立即停止
    private var startupTask: Task<Void, Never>?
    private var capturePreparationTask: Task<Void, Never>?
    private var captureGeneration: UInt64 = 0
    private var captureWatchdogs: [Int64: Task<Void, Never>] = [:]
    private let exposureApplication = OSAllocatedUnfairLock(initialState: CameraExposureApplication())
    private var isAdjustingAtFocusPoint = false
    @Published private(set) var exposureRange = CameraExposureRange()
    /// 正常情况下的目标帧率；由 sessionQueue 写入、压力回调 KVO 读取，用锁保护避免数据竞争
    private let nominalFPSLock = OSAllocatedUnfairLock<Double>(initialState: 30.0)
    @Published var isFocusLocked = false
    /// User intent is independent of focus-reticle lifetime and native processing.
    @Published var exposureBias: Float = 0

    /// 虚拟（或物理）设备 — 整个生命周期固定，不 swap。constituent 由系统按 zoom + `.restricted`
    /// 策略在内部切换。session 配置完成前为 nil。
    private var captureDevice: AVCaptureDevice?

    // MARK: - init / deinit / 设备发现

    override init() {
        let trace = DiagnosticTrace()
        diagnostics = trace
        flowDiagnostics = CameraFlowDiagnostics(trace: trace)
        super.init()
        livePhotoBuffer.onStateChanged { [weak self] in
            Task { @MainActor [weak self] in self?.updateLivePhotoCaptureState(reason: "buffer_changed") }
        }
        DiagnosticWatchdog.shared.addCamera(id: diagnostics.id, flow: flowDiagnostics) { [weak self] in self?.previewHealth() }
        diagnostics.event("camera_manager_init")
    }

    /// 按 iOS 26 推荐顺序选取后置 capture device。优先虚拟设备：让系统按 videoZoomFactor
    /// 在内部完成 constituent 切换（硬件级 crossfade，无黑屏，能切长焦就切、近物/暗光裁主摄）。
    /// 优先级：triple（UW+W+T）→ dual（W+T）→ dualWide（UW+W）→ 单 wide 兜底。
    private struct BackDeviceCache: @unchecked Sendable {
        var device: AVCaptureDevice?
    }
    nonisolated private static let cachedBackDevice = OSAllocatedUnfairLock(initialState: BackDeviceCache())

    /// Warm up discovery after the home page is usable, without opening the camera.
    static func prepareBackCameraDiscovery() async {
        await withCheckedContinuation { continuation in
            hardwareQueue.async {
                if AVCaptureDevice.authorizationStatus(for: .video) == .authorized {
                    DiagnosticTrace(id: "startup").measure("camera_discovery_warmup") {
                        _ = discoverBestCaptureDevice()
                    }
                }
                continuation.resume()
            }
        }
    }

    nonisolated private static func discoverBestCaptureDevice() -> AVCaptureDevice? {
        // All callers use hardwareQueue. Never hold a lock across media services calls.
        if let device = cachedBackDevice.withLock({ $0.device }), device.isConnected { return device }
        let priorities: [AVCaptureDevice.DeviceType] = [
            .builtInTripleCamera,
            .builtInDualCamera,
            .builtInDualWideCamera,
            .builtInWideAngleCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: priorities,
            mediaType: .video,
            position: .back
        )
        // DiscoverySession.devices 按 deviceTypes 顺序返回，取第一个即最高优先级
        let device = discovery.devices.first
        cachedBackDevice.withLock { $0.device = device }
        return device
    }

    static func deviceSupportsLiDARFillLight() async -> Bool {
        await withCheckedContinuation { continuation in
            hardwareQueue.async { continuation.resume(returning: CameraFillLight.configuration() != nil) }
        }
    }

    private(set) static var cachedHDRCaptureSupport: Bool?

    /// Inspect the same back camera used by the viewfinder, without starting a session.
    static func deviceSupportsHDRCapture() async -> Bool {
        guard PhotoCaptureMode.supportsHDR else { return false }
        if let cachedHDRCaptureSupport { return cachedHDRCaptureSupport }
        let supported: Bool? = await withCheckedContinuation { continuation in
            hardwareQueue.async {
                continuation.resume(returning: probeHDRCaptureSupport())
            }
        }
        // A live capture configuration may have confirmed support while the probe was queued.
        if cachedHDRCaptureSupport != true { cachedHDRCaptureSupport = supported }
        return cachedHDRCaptureSupport ?? false
    }

    nonisolated private static func probeHDRCaptureSupport() -> Bool? {
        guard let device = discoverBestCaptureDevice() else { return nil }
        // The native 24 MP size is delivered only through the deferred-photo pipeline.
        // Look across formats; the camera may currently be configured for Live Photo.
        if device.formats.contains(where: {
            $0.supportedMaxPhotoDimensions.contains(where: CameraCapturePolicy.requiresDeferredDelivery)
        }) { return true }

        // ProRAW is reported by a connected photo output. Creating an input before
        // authorization would show a permission prompt just for visiting Settings.
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized,
              let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let session = AVCaptureSession()
        let output = AVCapturePhotoOutput()
        session.sessionPreset = .photo
        guard session.canAddInput(input) else { return nil }
        session.addInput(input)
        guard session.canAddOutput(output) else { return nil }
        session.addOutput(output)
        return supportsHDRCapture(on: device, output: output)
    }

    nonisolated private static func supportsHDRCapture(on device: AVCaptureDevice, output: AVCapturePhotoOutput) -> Bool {
        CameraCapturePolicy.supportsHDRCapture(dimensions: device.activeFormat.supportedMaxPhotoDimensions,
            deferredDeliverySupported: output.isAutoDeferredPhotoDeliverySupported,
            proRAWSupported: output.isAppleProRAWSupported)
    }

    deinit {
        diagnostics.event("camera_manager_deinit")
        livePhotoBuffer.setEnabled(false)
        DiagnosticWatchdog.shared.removeCamera(id: diagnostics.id)
        // @MainActor class 的 deinit 在 Swift 6 中是 nonisolated，无法访问 @MainActor 隔离的属性。
        // observer / KVO 的生命周期已由 stopSession() 在 onDisappear 时托管。
        // 注意：stopRunning() 虽然线程安全，但是**阻塞调用**（Apple 文档：don't call on main thread）。
        // SwiftUI 释放 @StateObject 时 deinit 通常运行在主线程，若同步调用会阻塞导航返回动画。
        // 因此这里只做异步兜底；真正的停止已由 onDisappear → stopSession() 在 sessionQueue 处理。
        let graph = takeCaptureGraph()
        motionMonitor.stop()
        sessionQueue.async { [shutterAudio, diagnostics] in
            if let graph {
                Self.releaseSession(graph, shutterAudio: shutterAudio, trace: diagnostics)
            } else {
                shutterAudio.stop()
            }
        }
    }

    // MARK: - 2. 帧状态（线程安全的 pixelBuffer / first frame）

    nonisolated func recordPresentedPreview(_ frame: CameraPreviewFrame, at presentedAt: TimeInterval) {
        guard sessionIntent.withLock({ $0.permitsStart(frame.generation) }) else { return }
        previewFrames.recordPresented(frame, at: presentedAt)
    }

    func capturePreview(lutKey: String, lutIntensity: Float = 1) -> CameraPreviewFrame? {
        guard isReadyToCapture, let settledAt = framingSettledAt else { return nil }
        let generation = diagnosticGeneration
        let sourceRevision = lensSourceStability.withLock { $0.revision }
        let expectedCrop = previewZoomCrop()
        let now = ProcessInfo.processInfo.systemUptime
        guard let frame = previewFrames.presentedFrame, frame.lutKey == lutKey, frame.lutIntensity == lutIntensity,
                  frame.rotation == CameraOrientationPolicy.previewRotation(for: previewInterfaceOrientation),
                  abs(frame.outputSize.width / max(1, frame.outputSize.height) - previewAspectRatio) < 0.01,
                  CameraPreviewCapturePolicy.permits(frame: frame, generation: generation,
                    focalSequence: applyFocalToken, sourceRevision: sourceRevision,
                    settledAt: settledAt, expectedCrop: expectedCrop, now: now) else { return nil }
        return frame
    }

    /// Acknowledged shutter presses may wait for the requested lens and its first
    /// visible frame; they never freeze an old view and capture the new focal length.
    func waitForCapturePreview(lutKey: String, lutIntensity: Float = 1,
                               admission: CameraCaptureAdmission.Token) async -> CameraPreviewFrame? {
        while !Task.isCancelled, isCaptureAdmissionValid(admission),
              !lensCaptureGate.hasFailed, !admission.deadline.hasExpired() {
            if let frame = capturePreview(lutKey: lutKey, lutIntensity: lutIntensity) { return frame }
            do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
        }
        return nil
    }

    nonisolated func previewHealth() -> PreviewHealth { previewFrames.health() }

    nonisolated func setLatestPixelBuffer(_ buffer: CVPixelBuffer) {
        previewFrames.store(buffer, focalSequence: latestFocalRequest.withLock { $0 },
            sourceRevision: lensSourceStability.withLock { $0.revision },
            at: ProcessInfo.processInfo.systemUptime)
    }

    nonisolated func logFirstFrameOnce(width: Int, height: Int) {
        let shouldLog = previewFrames.claimFirstFrame()
        if shouldLog {
            let generation = diagnosticGeneration
            diagnostics.event("preview_first_buffer", "generation=\(generation) w=\(width) h=\(height)")
            Log.session.info("preview_first_frame w=\(width) h=\(height)")
            Task { @MainActor [weak self] in
                guard let self, self.sessionIntent.withLock({ $0.permitsStart(generation) }) else { return }
                self.didReceiveFirstPreviewFrame()
            }
        }
    }

    /// 仅在值真正变化时写入 @Published 属性，避免无意义的 objectWillChange 发布
    private func setReadiness(_ value: CameraReadiness) {
        if readiness != value {
            readiness = value
            if value == .ready { sessionIntent.withLock { $0.didBecomeReady() } }
            diagnostics.event("camera_state", "state=\(value.logValue) generation=\(diagnosticGeneration)")
            Log.session.info("camera_readiness state=\(value.logValue, privacy: .public)")
        }
        updateEntryClock()
        if value == .failed {
            failEntry(cameraPermissionDenied ? .permissionDenied : .cameraUnavailable)
        } else {
            refreshEntryReadiness()
        }
        updateCaptureControls()
    }

    /// 每次冷配置/恢复 session 都重新等一张新帧，杜绝旧 pixel buffer 让 UI 过早解锁。
    private func beginCameraPreparation(_ state: CameraReadiness = .configuring) {
        framingSettledAt = nil
        flowDiagnostics.reset(generation: diagnosticGeneration)
        hasReceivedPreviewFrame = false
        previewFrames.resetFirstFrame()
        previewFrames.clearFrames()
        setReadiness(state)
    }

    private func didReceiveFirstPreviewFrame() {
        hasReceivedPreviewFrame = true
        promoteReadinessIfPossible()
    }

    /// UI ready 的单一判定点：session 配置完成、当前周期首帧已到、初始焦段与 ZSL grace 已稳定。
    private func promoteReadinessIfPossible() {
        // Frames may already be flowing while startRunning is still returning on the hardware queue.
        guard isCameraVisible, readiness != .configuring, readiness != .failed,
              !sessionInterrupted, sessionIntent.withLock({ $0.wantsRunning }) else { return }
        if lensCaptureGate.hasFailed {
            // An entry cannot recover by polling a terminally failed focal request.
            // After entry, leave the focal controls available for an explicit retry.
            if entryPreparation.isPreparing { setReadiness(.failed) }
            return
        }
        guard sessionConfigured,
              hasReceivedPreviewFrame,
              !lensCaptureGate.isTransitioning else {
            if sessionConfigured && readiness != .failed {
                setReadiness(.waitingForFirstFrame)
            }
            return
        }
        setReadiness(.ready)
    }

    private func setCameraDenied(_ denied: Bool) {
        if cameraPermissionDenied != denied { cameraPermissionDenied = denied }
    }
    private func setLocationDenied(_ denied: Bool) {
        if locationPermissionDenied != denied { locationPermissionDenied = denied }
    }

    // MARK: - Entry preparation

    func updateEntryLUT(expectedKey: String, preparedKey: String?) {
        entryCoordinator.updateEntryLUT(expectedKey: expectedKey, preparedKey: preparedKey)
    }
    func updateEntryPipelineReady(_ ready: Bool) { entryCoordinator.updateEntryPipelineReady(ready) }
    var isCaptureSceneActive: Bool { entryCoordinator.entrySceneIsActive }

    func setEntrySceneActive(_ active: Bool) { entryCoordinator.setEntrySceneActive(active) }
    func setReviewingPhotos(_ reviewing: Bool) { entryCoordinator.setReviewingPhotos(reviewing) }
    func needsPreviewRender(lutKey: String, capturedAt: TimeInterval) -> Bool {
        entryCoordinator.needsPreviewRender(lutKey: lutKey, capturedAt: capturedAt)
    }
    func previewDidRender(generation: UInt64, lutKey: String, capturedAt: TimeInterval) {
        entryCoordinator.previewDidRender(generation: generation, lutKey: lutKey, capturedAt: capturedAt)
    }
    private func entryDeviceConfigurationFinished(generation: UInt64, completedAt: TimeInterval, status: String) {
        entryCoordinator.entryDeviceConfigurationFinished(generation: generation, completedAt: completedAt, status: status)
    }
    func previewRendererUnavailable() { entryCoordinator.previewRendererUnavailable() }
    func previewDidFail(generation: UInt64, lutKey: String) {
        entryCoordinator.previewDidFail(generation: generation, lutKey: lutKey)
    }
    @discardableResult
    func entryLUTPreparationFailed(key: String) -> Bool { entryCoordinator.entryLUTPreparationFailed(key: key) }
    func retryEntryPreparation() {
        stopSession()
        entryCoordinator.resetFailures()
        requestCameraPermission()
    }
    private func updateEntryClock() { entryCoordinator.updateEntryClock() }
    private func beginEntryPreparation(generation: UInt64) { entryCoordinator.beginEntryPreparation(generation: generation) }
    private func refreshEntryReadiness() { entryCoordinator.refreshEntryReadiness() }
    private func failEntry(_ failure: CameraEntryPreparation.Failure) { entryCoordinator.failEntry(failure) }
    private func cancelEntryPreparation() { entryCoordinator.cancelEntryPreparation() }
    private func publishEntry(_ next: CameraEntryPreparation) { entryCoordinator.publishEntry(next) }

    // MARK: - 3. Physical orientation

    private func startOrientationMonitoring() {
        motionMonitor.start(trace: diagnostics) { [weak self] orientation in
            guard let self, self.isCameraVisible, orientation != self.currentDeviceOrientation else { return }
            self.currentDeviceOrientation = orientation
        }
    }

    /// 监听 RotationCoordinator 的 horizon-level capture 角度。该值依赖 motion sensor 异步收敛——
    /// 如果用户横屏入页，光在 configureAndStartSession 末尾同步读一次会读到尚未收敛的默认值,
    /// 把 photoOutput.connection.videoRotationAngle 钉死成错向，导致出片永远是错角度。KVO 联动后,
    /// motion 数据一到位就 reapply，与 Apple 在 RotationCoordinator 文档里推荐的做法一致。
    private func observeCaptureRotationAngle() {
        captureRotationObservation?.invalidate()
        guard let coordinator = rotationCoordinator else { return }
        captureRotationObservation = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture,
            options: [.initial, .new]
        ) { [weak self] _, _ in
            Task { @MainActor in
                self?.applyVideoOrientationToOutputs()
            }
        }
    }

    func updatePreviewInterfaceOrientation(_ orientation: UIInterfaceOrientation) {
        guard orientation != .unknown, orientation != previewInterfaceOrientation else { return }
        previewInterfaceOrientation = orientation
        diagnostics.event("preview_interface_rotation", "interface=\(orientation.rawValue) preview_deg=\(Int(previewRotationAngle))")
    }

    nonisolated private static func applyRotation(_ angle: CGFloat, to connection: AVCaptureConnection?) {
        guard let connection, connection.videoRotationAngle != angle,
              connection.isVideoRotationAngleSupported(angle) else { return }
        connection.videoRotationAngle = angle
    }

    private func applyVideoOrientationToOutputs() {
        // The window determines preview geometry; gravity determines the native still
        // and buffered movie's frozen capture orientation. A locked phone stays portrait.
        guard sessionConfigured, let graph else { return }
        guard let captureAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture else { return }
        let intent = sessionIntent
        let generation = diagnosticGeneration
        sessionQueue.async {
            guard intent.withLock({ $0.permitsStart(generation) }) else { return }
            Self.applyRotation(captureAngle, to: graph.photo.connection(with: .video))
        }
        Log.orientation.info("rotation_requested capture=\(Int(captureAngle))° device=\(self.currentDeviceOrientation.rawValue)")
    }

    // MARK: - 4. 对焦 / 曝光补偿

    private var isExposing: Bool {
        captureAdmission.withLock { $0.isBusy } || capturePreparationTask != nil ||
            inFlightCaptures.values.contains { !$0.shutterReleased }
    }

    private func updateCaptureControls() {
        let enabled = entryPreparation.isRevealed && readiness == .ready && !isExposing
        systemControls?.setEnabled(enabled)
    }

    /// Freeze hardware settings before the view awaits storage reservation.
    func beginCaptureAdmission() -> CameraCaptureAdmission.Token? {
        guard entryPreparation.isRevealed, readiness == .ready, isCaptureAvailable, !isExposing,
              sessionIntent.withLock({ $0.wantsRunning }) else { return nil }
        let generation = diagnosticGeneration
        let focalSequence = applyFocalToken
        let focalLength = currentFocalLength.rawValue
        let userBias = exposureBias
        let flashEnabled = flashMode == .on
        let rotationAngle = rotationCoordinator.map { Double($0.videoRotationAngleForHorizonLevelCapture) }
        latestFocalRequest.withLock { $0 = focalSequence }
        let token = captureAdmission.withLock {
            $0.begin(sessionGeneration: generation, focalSequence: focalSequence,
                focalLength: focalLength, exposureBias: userBias,
                flashEnabled: flashEnabled, rotationAngle: rotationAngle)
        }
        if token != nil, let device = videoCaptureDevice,
           exposureApplication.withLock({ $0.retryFailed(userBias) }) {
            diagnostics.event("exposure_bias_retry", "ev=\(userBias)")
            scheduleExposureApplication(device: device)
        }
        updateCaptureControls()
        return token
    }

    func isCaptureAdmissionValid(_ token: CameraCaptureAdmission.Token) -> Bool {
        let generation = diagnosticGeneration
        return sessionIntent.withLock { $0.permitsStart(token.sessionGeneration) } &&
            captureAdmission.withLock { $0.permits(token, generation: generation) }
    }

    @discardableResult
    func cancelCaptureAdmission(_ token: CameraCaptureAdmission.Token) -> Bool {
        // An already cancelled/released token is safe to finish. An issued one is not.
        let (cancelled, wasActive) = captureAdmission.withLock { state in
            let wasActive = state.active == token
            return (!wasActive || state.cancel(token), wasActive)
        }
        if cancelled, wasActive, token.deadline.hasExpired() {
            exposureApplication.withLock { $0.markTimedOut() }
        }
        if cancelled, wasActive {
            capturePreparationTask?.cancel()
            capturePreparationTask = nil
            captureGeneration &+= 1
            for id in inFlightCaptures.keys.filter({ inFlightCaptures[$0]?.admission == token }) {
                deliverCaptureIfReady(id: id, terminal: true,
                    failure: token.deadline.hasExpired() ? .preparationTimedOut : .cancelled)
            }
        }
        updateCaptureControls()
        return cancelled
    }

    /// Exposed bytes keep their checkpoint path. Pending reservations and native invocations
    /// are cancelled instead of being carried into a later session generation.
    private func cancelUnexposedCapture() {
        capturePreparationTask?.cancel()
        guard let cancelled = captureAdmission.withLock({ $0.cancelUnissued() }) else { return }
        for id in inFlightCaptures.keys.filter({ inFlightCaptures[$0]?.admission == cancelled }) {
            deliverCaptureIfReady(id: id, terminal: true,
                failure: lensSwitchFailed ? .lensUnavailable : .interrupted)
        }
        updateCaptureControls()
    }

    private func configureDevice(_ operation: @escaping @Sendable (AVCaptureDevice) -> Void) {
        guard let device = videoCaptureDevice else { return }
        sessionQueue.async {
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                operation(device)
            } catch {
                Log.session.error("device_configuration_failed error=\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func setFocusAndExposure(normalizedPoint: CGPoint, resetExposure: Bool = true) {
        diagnostics.event("focus_requested", "readiness=\(readiness.logValue) exposing=\(isExposing)")
        guard !isExposing, videoCaptureDevice != nil else { return }
        let exposureMode: AVCaptureDevice.ExposureMode = graph?.fillLight == nil ? .autoExpose : .continuousAutoExposure
        configureDevice { device in
            if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = normalizedPoint }
            if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = normalizedPoint }
            if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            if device.isExposureModeSupported(exposureMode) { device.exposureMode = exposureMode }
        }
        if resetExposure { setExposureBias(0) }
        isFocusLocked = true
        startFocusHoldTimer()
    }

    /// Coalesce touch updates; completion confirms native application, not full AE convergence.
    func setExposureBias(_ bias: Float) {
        guard !isExposing, let device = videoCaptureDevice,
              let clamped = exposureRange.clamp(bias) else { return }
        exposureBias = clamped
        let shouldSchedule = exposureApplication.withLock { $0.request(clamped) }
        guard shouldSchedule else { return }
        scheduleExposureApplication(device: device)
    }

    private func scheduleExposureApplication(device: AVCaptureDevice) {
        let application = exposureApplication
        let intent = sessionIntent
        let generation = diagnosticGeneration
        let trace = diagnostics
        let delay = application.withLock { $0.cadence.delay(at: ProcessInfo.processInfo.systemUptime) }
        sessionQueue.asyncAfter(deadline: .now() + delay) {
            guard intent.withLock({ $0.permitsStart(generation) }),
                  let request = application.withLock({ $0.takePending() }),
                  application.withLock({ $0.permits(request) }) else { return }
            let applying = trace.span("exposure_bias_apply", "ev=\(request.bias) sequence=\(request.sequence)")
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                guard application.withLock({ $0.permits(request) }),
                      intent.withLock({ $0.permitsStart(generation) }) else {
                    applying.end("superseded")
                    return
                }
                device.setExposureTargetBias(request.bias) { time in
                    application.withLock { $0.acknowledge(request, bufferTime: time) }
                    applying.end(time.isNumeric ? "applied" : "unconfirmed",
                        "sequence=\(request.sequence) buffer_time=\(time.seconds)")
                }
            } catch {
                application.withLock { $0.fail(request) }
                applying.end("error", Diagnostics.errorFields(error))
            }
        }
    }

    func beginFocusAdjustment() {
        isAdjustingAtFocusPoint = true
        focusHoldTimer?.invalidate()
        focusHoldTimer = nil
    }

    func endFocusAdjustment() {
        guard isAdjustingAtFocusPoint else { return }
        isAdjustingAtFocusPoint = false
        refreshFocusHold()
    }

    private func waitForExposureApplication(admission: CameraCaptureAdmission.Token,
                                            trace: DiagnosticTrace) async -> CameraCaptureFailure? {
        let waiting = trace.span("exposure_bias_wait", "ev=\(admission.exposureBias)")
        let deadline = min(admission.deadline.uptime, ProcessInfo.processInfo.systemUptime + 1)
        while !Task.isCancelled, isCaptureAdmissionValid(admission),
              !exposureApplication.withLock({ $0.isReady || $0.hasFailed }),
              ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
        }
        let failure: CameraCaptureFailure?
        if lensSwitchFailed { failure = .lensUnavailable }
        else if !isCaptureAdmissionValid(admission) { failure = .interrupted }
        else if Task.isCancelled { failure = .cancelled }
        else if exposureApplication.withLock({ $0.hasFailed }) { failure = .exposureFailed }
        else if exposureApplication.withLock({ $0.isReady }) { failure = nil }
        else {
            exposureApplication.withLock { $0.markTimedOut() }
            failure = .exposureTimedOut
        }
        waiting.end(failure?.rawValue ?? "ready")
        return failure
    }

    /// 对焦完成回调（KVO isAdjustingFocus → false）
    private func onFocusCompleted() {
        diagnostics.event("focus_completed")
        // 对焦完成后可用于触发 UI 更新（如对焦框缩小动画）
        // 注意：此回调对 continuousAutoFocus 的每次重收敛也会触发，不只是 tap-to-focus。
        // 日志主要用于诊断 tap 是否真的让镜组动了——lensPosition 会从原值收敛到目标。
        if let device = videoCaptureDevice {
            Log.session.debug("focus_completed device=\(device.localizedName, privacy: .public) lens_position=\(String(format: "%.3f", device.lensPosition)) mode=\(device.focusMode.rawValue) locked=\(self.isFocusLocked)")
        }
        NotificationCenter.default.post(name: .focusDidComplete, object: nil)
    }

    private func startFocusHoldTimer() {
        focusHoldTimer?.invalidate()
        guard !isAdjustingAtFocusPoint else { return }
        focusHoldTimer = Timer.scheduledTimer(withTimeInterval: tapFocusHoldDuration, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.restoreContinuousFocus()
            }
        }
    }

    /// 用户结束对焦点调整后重置 3s 保持计时器，
    /// 让 reticle 不会在用户还在交互时突然消失。仅在已锁定状态下生效，避免无端续期。
    func refreshFocusHold() {
        guard isFocusLocked else { return }
        startFocusHoldTimer()
    }

    /// Restore continuous AF/AE after the temporary point hold, preserving the user EV.
    func restoreContinuousFocus() {
        guard !isExposing, !isAdjustingAtFocusPoint else { startFocusHoldTimer(); return }
        focusHoldTimer?.invalidate()
        focusHoldTimer = nil
        isFocusLocked = false
        configureDevice { device in
            if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
        }
    }

    // MARK: - 5. Flash (native metering and white balance)

    func toggleFlashMode() {
        guard !isExposing else { return }
        flashMode = (flashMode == .on) ? .off : .on
    }

    // MARK: - 6. 权限

    func requestCameraPermission() {
        diagnostics.event("camera_open_requested", "app_state=\(UIApplication.shared.applicationState.rawValue)")
        isCameraVisible = true
        guard UIApplication.shared.applicationState != .background else {
            sessionIntent.withLock { _ = $0.request(running: false) }
            startupTask?.cancel()
            return
        }
        let token = sessionIntent.withLock { $0.request(running: true) }
        beginEntryPreparation(generation: token)
        startupTask?.cancel()
        startupTask = Task { [weak self] in
            guard let self else { return }
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            self.diagnostics.event("camera_permission_status", "status=\(status.rawValue)")
            Log.session.info("permission_camera_status status=\(status.rawValue)")
            switch status {
            case .authorized:
                self.setCameraDenied(false)
                await self.configureAndStartSession(token: token)
                if Task.isCancelled { return }
                self.startLocationServices()
            case .notDetermined:
                self.setReadiness(.requestingPermission)
                let permission = self.diagnostics.span("camera_permission_wait")
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                permission.end(granted ? "granted" : "denied")
                Log.session.info("permission_camera_result granted=\(granted)")
                if Task.isCancelled { return }
                if granted {
                    self.setCameraDenied(false)
                    await self.configureAndStartSession(token: token)
                    if Task.isCancelled { return }
                    self.startLocationServices()
                } else {
                    self.setCameraDenied(true)
                    self.setReadiness(.failed)
                }
            case .denied, .restricted:
                Log.session.error("permission_camera_denied")
                self.setCameraDenied(true)
                self.setReadiness(.failed)
            @unknown default:
                self.setReadiness(.failed)
                break
            }
        }
    }

    // MARK: - 6b. Live Photo 录音（麦克风输入 + 混音音频会话）

    /// Preserve any external playback already active when the user enters Live Photo.
    func setPhotoCaptureMode(_ mode: PhotoCaptureMode, sound: Bool = true) {
        diagnostics.event("capture_mode_requested", "mode=\(mode.rawValue) sound=\(sound)")
        switch mode {
        case .livePhoto where LivePhotoEncoderConfiguration.isSupported: photoCaptureModeDesired = .livePhoto
        case .hdr where PhotoCaptureMode.supportsHDR: photoCaptureModeDesired = .hdr
        default: photoCaptureModeDesired = .quality
        }
        livePhotoAudio.select(sound: livePhotoCaptureDesired && sound,
            otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying)
        reconcilePhotoDelivery()
        reconcileAudioInput()
        updateLivePhotoBuffer()
    }

    /// Deferred delivery is an output-wide option. Apply changes between captures
    /// so the output can serve 24 MP stills, direct ProRAW HDR, and Live Photo.
    private func reconcilePhotoDelivery() {
        guard isCameraVisible, sessionConfigured, let device = videoCaptureDevice, let graph,
              sessionIntent.withLock({ $0.wantsRunning }) else { return }
        guard inFlightCaptures.isEmpty, !photoDeliveryConfigurationPending else {
            photoDeliveryReconciliationPending = true
            return
        }
        photoDeliveryReconciliationPending = false
        let mode = photoCaptureModeDesired
        let authorized = PhotoLibrary.isAuthorized
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions
        let photoOutput = graph.photo
        let deferredSupported = photoOutput.isAutoDeferredPhotoDeliverySupported
        let (selected, enabled) = CameraCapturePolicy.photoDelivery(from: dimensions,
            deferredDeliverySupported: deferredSupported,
            photosAuthorized: authorized, mode: mode)
        let configured = photoOutput.maxPhotoDimensions
        let dimensionsChanged = selected.map { $0.width != configured.width || $0.height != configured.height } ?? false
        // Quality and HDR can use the same processed 24 MP output.
        guard dimensionsChanged || enabled != photoOutput.isAutoDeferredPhotoDeliveryEnabled else {
            if usesDeferredPhotoDelivery != enabled { usesDeferredPhotoDelivery = enabled }
            return
        }
        photoDeliveryConfigurationPending = true
        // Invalidate an already-admitted old frame before hardware work can
        // race the output change. Fresh frames are gated again after commit.
        let stamp = focalRequestStamp()
        lensSourceStability.withLock { source in
            _ = source.record(stamp: stamp, observationEpoch: source.observationEpoch,
                at: ProcessInfo.processInfo.systemUptime)
        }
        let generation = diagnosticGeneration
        let output = photoOutput
        let videoOutput = graph.video
        let captureSession = graph.session
        let trace = diagnostics
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.sessionIntent.withLock({ $0.permitsStart(generation) }) {
                let switching = trace.span("photo_delivery_apply", "mode=\(mode.rawValue) deferred=\(enabled)")
                captureSession.beginConfiguration()
                self.configurePhotoDelivery(output: output, device: device, mode: mode, photosAuthorized: authorized)
                captureSession.commitConfiguration()
                switching.end("configured", "live_supported=\(output.isLivePhotoCaptureSupported) live_enabled=\(output.isLivePhotoCaptureEnabled) preview_proxy=\(videoOutput.deliversPreviewSizedOutputBuffers)")
            }
            Task { @MainActor in
                guard self.session === captureSession else { return }
                self.photoDeliveryConfigurationPending = false
                // A pause keeps this output. Release its outstanding request even when the
                // generation changed, then apply the latest selection if it is running again.
                guard self.diagnosticGeneration == generation else {
                    self.reconcilePhotoDelivery()
                    return
                }
                self.usesDeferredPhotoDelivery = output.isAutoDeferredPhotoDeliveryEnabled
                self.usesPreviewProxyBuffers = videoOutput.deliversPreviewSizedOutputBuffers
                // In-flight callbacks from the old output cannot authorize the
                // first capture in the new mode, even at the same focal length.
                let stamp = self.focalRequestStamp()
                self.lensSourceStability.withLock { source in
                    _ = source.record(stamp: stamp, observationEpoch: source.observationEpoch,
                        at: ProcessInfo.processInfo.systemUptime)
                }
                self.previewFrames.clearFrames()
                self.beginLensSwitch(zoom: self.currentZoomFactor, zslGraceMs: 250, maxWaitMs: 2_500)
                self.updateLivePhotoCaptureState(reason: "photo_delivery_changed")
                self.prepareForFirstCapture()
                self.reconcilePhotoDelivery()
                self.updateCaptureControls()
            }
        }
    }

    /// 把 session 的音频输入收敛到当前 Live Photo 的收音策略。session 未配置完成时 no-op
    /// （configureAndStartSession 末尾会再调一次）。需要麦克风但未授权时按需申请权限。
    private func reconcileAudioInput() {
        guard isCameraVisible, sessionConfigured, sessionIntent.withLock({ $0.wantsRunning }) else { return }
        guard inFlightCaptures.isEmpty else { audioReconciliationPending = true; return }
        audioReconciliationPending = false
        guard livePhotoAudio == .microphone else {
            microphonePermissionDenied = false
            applyAudioInput(enabled: false)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphonePermissionDenied = false
            applyAudioInput(enabled: true)
        case .notDetermined:
            guard !audioPermissionRequestPending else { return }
            audioPermissionRequestPending = true
            updateEntryClock()
            Task { @MainActor [weak self] in
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                guard let self else { return }
                self.audioPermissionRequestPending = false
                self.updateEntryClock()
                self.microphonePermissionDenied = !granted
                if granted, self.livePhotoAudio == .microphone, AVAudioSession.sharedInstance().isOtherAudioPlaying {
                    self.livePhotoAudio = .preservePlayback
                }
                Log.session.info("permission_mic_result granted=\(granted)")
                // Permission can finish after navigation/backgrounding or during a capture.
                // Re-enter the same lifecycle/in-flight gate instead of changing the graph here.
                self.reconcileAudioInput()
            }
        case .denied, .restricted:
            // 权限被拒时仍可拍摄静音 Live Photo。
            microphonePermissionDenied = true
            applyAudioInput(enabled: false)
            Log.session.info("permission_mic_denied → silent_live_photo")
        @unknown default:
            applyAudioInput(enabled: false)
        }
    }

    /// 把麦克风输入增删收敛到 `enabled`，全程串行在 sessionQueue 上、以 session 当前 inputs 为**真值**
    /// 判断（不依赖可能滞后的主线程 flag），所以快速连按开关也不会出现「该关没关 / 重复挂」的竞态。
    private func applyAudioInput(enabled: Bool) {
        guard let graph else { return }
        let generation = diagnosticGeneration
        let intent = sessionIntent
        let captureSession = graph.session
        let trace = diagnostics
        let queuedAt = ProcessInfo.processInfo.systemUptime
        sessionQueue.async { [weak self] in
            guard let self, intent.withLock({ $0.permitsStart(generation) }) else { return }
            let applying = trace.span("audio_input_apply", "enabled=\(enabled) queue_wait_ms=\(Diagnostics.milliseconds(since: queuedAt))")
            let existing = Self.audioInput(in: captureSession)
            if (existing != nil) != enabled {
                captureSession.beginConfiguration()
                if let existing { captureSession.removeInput(existing) }
                else { self.attachLiveMicrophone(to: graph) }
                captureSession.commitConfiguration()
                if Self.audioInput(in: captureSession) == nil {
                    self.shutterAudio.configure(recording: false, output: graph.photo)
                }
            }
            let attached = Self.audioInput(in: captureSession) != nil
            applying.end("finished", "attached=\(attached)")
            Task { @MainActor in
                self.entryAudioConfigurationFinished(generation: generation, requested: enabled, attached: attached)
            }
        }
    }

    /// Called inside a graph configuration on the hardware queue. A failed recording
    /// session leaves the Live Photo video-only.
    nonisolated private func attachLiveMicrophone(to graph: CaptureGraph) {
        guard shutterAudio.configure(recording: true, output: graph.photo),
              let microphone = AVCaptureDevice.default(for: .audio),
              let input = try? AVCaptureDeviceInput(device: microphone),
              graph.session.canAddInput(input) else {
            Log.session.error("audio_input_unavailable")
            return
        }
        graph.session.addInput(input)
    }

    private func refreshLivePhotoAudioForSession(generation: UInt64) async {
        liveMicrophoneAttached = false
        guard livePhotoAudio != .disabled else { return }
        // A background stop may still be deactivating AVAudioSession. Serialize
        // the route query with that stop, without waiting on the UI thread.
        let playing = await withCheckedContinuation { continuation in
            sessionQueue.async {
                continuation.resume(returning: AVAudioSession.sharedInstance().isOtherAudioPlaying)
            }
        }
        guard sessionIntent.withLock({ $0.permitsStart(generation) }) else { return }
        livePhotoAudio.select(sound: livePhotoAudio != .disabled, newSession: true, otherAudioPlaying: playing)
    }

    private func entryAudioConfigurationFinished(generation: UInt64, requested: Bool, attached: Bool) {
        guard !audioPermissionRequestPending, sessionIntent.withLock({ $0.permitsStart(generation) }) else { return }
        let desired = livePhotoAudio == .microphone && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        guard desired == requested else { return }
        liveMicrophoneAttached = attached
        updateLivePhotoBuffer()
        diagnostics.event("camera_entry_audio_settled", "generation=\(generation) requested=\(requested) attached=\(attached) silent_fallback=\(requested && !attached)")
        var next = entryPreparation
        next.preparedAudio(generation: generation)
        publishEntry(next)
        refreshEntryReadiness()
    }

    /// 当前 session 里已挂的麦克风输入（无则 nil）。nonisolated：供 sessionQueue 闭包做真值判断。
    nonisolated private static func audioInput(in session: AVCaptureSession) -> AVCaptureDeviceInput? {
        session.inputs
            .compactMap { $0 as? AVCaptureDeviceInput }
            .first { $0.device.hasMediaType(.audio) }
    }

    // MARK: - 7. Session 配置

    /// 在专用串行队列上配置并启动 AVCaptureSession。虚拟设备模式（iOS 26 推荐）：
    /// 单 input（如 .builtInTripleCamera），constituent 切换由系统在内部完成，不再需要 swap。
    private func configureAndStartSession(token: UInt64, allowsFillLight: Bool = true) async {
        let trace = diagnostics
        trace.event("camera_configuration_requested", "generation=\(token)")
        if sessionConfigured, let graph {
            await resumeConfiguredSession(graph, generation: token)
            return
        }
        startOrientationMonitoring()
        let fillConfiguration: CameraFillLight.Configuration?
        if allowsFillLight, photoCaptureModeDesired == .quality,
           UserDefaults.standard.bool(forKey: CameraFillLightPolicy.preferenceKey) {
            fillConfiguration = await withCheckedContinuation { continuation in
                sessionQueue.async { continuation.resume(returning: CameraFillLight.configuration()) }
            }
        } else {
            fillConfiguration = nil
        }
        if fillConfiguration == nil, captureDevice == nil {
            captureDevice = await withCheckedContinuation { continuation in
                let queuedAt = ProcessInfo.processInfo.systemUptime
                sessionQueue.async {
                    trace.event("device_discovery_dequeued", "wait_ms=\(Diagnostics.milliseconds(since: queuedAt))")
                    let device = trace.measure("device_discovery") { Self.discoverBestCaptureDevice() }
                    continuation.resume(returning: device)
                }
            }
        }
        guard !Task.isCancelled, sessionIntent.withLock({ $0.permitsStart(token) }) else { return }
        guard let device = fillConfiguration?.device ?? captureDevice else {
            diagnostics.event("camera_unavailable", "reason=no_capture_device generation=\(token)")
            setReadiness(.failed)
            return
        }
        // Native 24 MP processing must round-trip through Photos. Request the same
        // read/write permission already used by saving, before configuring this output.
        if fillConfiguration == nil, !PhotoLibrary.isAuthorized {
            let supports24MP = await withCheckedContinuation { continuation in
                sessionQueue.async {
                    continuation.resume(returning: device.formats.contains {
                        $0.supportedMaxPhotoDimensions.contains(where: CameraCapturePolicy.requiresDeferredDelivery)
                    })
                }
            }
            if supports24MP { try? await PhotoLibrary.ensureAuthorized(trace: trace) }
        }
        guard !Task.isCancelled, sessionIntent.withLock({ $0.permitsStart(token) }) else { return }
        let intent = sessionIntent
        // A cold start after cancelling configuration needs a new graph. A fully
        // configured session is retained by the separate background-resume path.
        let previousGraph = takeCaptureGraph()
        systemControls?.invalidate()
        systemControls = nil
        let shutterAudio = self.shutterAudio
        let graph = await withCheckedContinuation { continuation in
            sessionQueue.async {
                if let previousGraph {
                    Self.releaseSession(previousGraph, shutterAudio: shutterAudio, trace: trace)
                }
                let graph = trace.measure("camera_capture_graph_create") {
                    CaptureGraph(fillLight: fillConfiguration.map(CameraFillLight.init(configuration:)))
                }
                continuation.resume(returning: graph)
            }
        }
        guard !Task.isCancelled, intent.withLock({ $0.permitsStart(token) }) else { return }
        captureGraph.withLock { $0 = graph }
        beginCameraPreparation()
        if #available(iOS 18.0, *) {
            systemControls = CameraSystemControlsAdapter(trace: trace, hardwareQueue: sessionQueue,
                onFocalLength: { [weak self] option in self?.setFocalLength(option) },
                onExposure: { [weak self] bias in
                    guard let self, self.videoCaptureDevice === device, !self.isExposing else { return }
                    self.exposureApplication.withLock { $0.acceptSystemChange() }
                    self.exposureBias = bias
                })
        }
        let configTimer = Log.perf("session_configure", logger: Log.session)
        Log.session.info("session_config_begin device=\(device.localizedName, privacy: .public)")

        let captureSession = graph.session
        let output = graph.photo
        let videoOutput = graph.video
        let audioOutput = graph.audio
        let previewQueue = self.previewQueue
        let controls = systemControls
        // 把 MainActor 上的 currentFocalLength 抓到 closure 里——sessionQueue 上不能跨回主 actor 读
        let initialFocal = currentFocalLength
        // 建图期挂麦克风的期望状态同样在 MainActor 上快照；快照后的变化由 reconcile 收敛。
        await refreshLivePhotoAudioForSession(generation: token)
        guard !Task.isCancelled, intent.withLock({ $0.permitsStart(token) }) else { return }
        let audioDesired = livePhotoAudio == .microphone
        let modeDesired = photoCaptureModeDesired
        let photosAuthorized = PhotoLibrary.isAuthorized
        let queuedAt = Log.now()
        let hardwareCompletedAt = OSAllocatedUnfairLock<TimeInterval?>(initialState: nil)

        let configuredFocalInfo: DeviceFocalInfo? = await withCheckedContinuation { continuation in
            sessionQueue.async {
                var preparedFocalInfo: DeviceFocalInfo?
                var focalFormat: AVCaptureDevice.Format?
                defer {
                    hardwareCompletedAt.withLock { $0 = ProcessInfo.processInfo.systemUptime }
                    continuation.resume(returning: preparedFocalInfo)
                }
                guard intent.withLock({ $0.permitsStart(token) }) else {
                    trace.event("session_start_discarded", "generation=\(token) reason=stale_intent")
                    return
                }
                let configurationStarted = Log.now()
                Log.session.info("session_queue_wait ms=\(Log.ms(since: queuedAt))")
                trace.event("session_queue_acquired", "generation=\(token) wait_ms=\(Log.ms(since: queuedAt))")
                trace.measure("session_begin_configuration") { captureSession.beginConfiguration() }
                trace.measure("session_preset") { captureSession.sessionPreset = .photo }
                // 自管 AVAudioSession（混音保活背景音乐）——不让 AVCapture 在加麦克风时独占式抢占音频。
                // 麦克风与强制开启快门声共用同一音频会话。
                captureSession.automaticallyConfiguresApplicationAudioSession = false

                do {
                    let videoInput = try trace.measure("session_input_create") { try AVCaptureDeviceInput(device: device) }
                    if captureSession.canAddInput(videoInput) {
                        trace.measure("session_input_add") { captureSession.addInput(videoInput) }
                    }

                    if audioDesired, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized {
                        trace.measure("session_audio_input_add") { self.attachLiveMicrophone(to: graph) }
                    }

                    trace.measure("session_format") {
                        self.applyBestFormatAndModes(on: device, allowsDeferredDelivery: photosAuthorized && modeDesired != .livePhoto,
                            preferredFormat: fillConfiguration?.video)
                    }
                    let info = trace.measure("session_focal_info") {
                        DeviceFocalInfo.from(virtualDevice: device, nativeMainOnly: fillConfiguration != nil)
                    }
                    preparedFocalInfo = info
                    focalFormat = device.activeFormat
                    // 关键：在 startRunning 之前把 videoZoomFactor 设到目标焦段，让 ZSL ring 一开始就
                    // 只收正确 constituent 的帧——见 setInitialFocalLength 注释里的 race 根因 + 修复。
                    if let info {
                        trace.measure("session_initial_focal") { self.setInitialFocalLength(on: device, focal: initialFocal, info: info) }
                    }

                    let photoSetup = trace.span("session_photo_output")
                    if captureSession.canAddOutput(output) {
                        captureSession.addOutput(output)

                        // Quality is preferred at both output and request.
                        // 预热与每次拍摄使用同一策略；具体计算摄影算法仍由系统按场景选择。
                        output.isLivePhotoCaptureEnabled = false
                        output.maxPhotoQualityPrioritization = CameraCapturePolicy.qualityPrioritization
                        if output.isZeroShutterLagSupported {
                            // A buffered frame may predate the selected lamp level.
                            output.isZeroShutterLagEnabled = fillConfiguration == nil
                        }
                        if output.isResponsiveCaptureSupported {
                            output.isResponsiveCaptureEnabled = true
                        }
                        if output.isFastCapturePrioritizationSupported {
                            output.isFastCapturePrioritizationEnabled = false
                        }

                        // Still-photo dimensions remain independent of preview proxy size.
                        self.configurePhotoDelivery(output: output, device: device, mode: modeDesired, photosAuthorized: photosAuthorized)
                    }

                    photoSetup.end()
                    let previewSetup = trace.span("session_preview_output")
                    CameraPerformancePolicy.configurePreviewOutput(videoOutput,
                        sourceDimensions: CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription))
                    trace.event("preview_output_policy", "strategy=\(videoOutput.automaticallyConfiguresOutputBufferDimensions ? "automatic_proxy" : "scaled_video") mode=\(modeDesired.rawValue)")
                    if captureSession.canAddOutput(videoOutput) {
                        captureSession.addOutput(videoOutput)
                        // connection 在 addOutput 后才存在；必须在 commitConfiguration 前/后任意时机设置。
                        // 这里紧跟 addOutput 设置，与其他输出配置一起原子提交，避免首帧抖动可见。
                        self.applyPreviewStabilization(output: videoOutput, device: device)
                    }
                    if let fillLight = graph.fillLight,
                       (videoOutput.connection(with: .video) == nil || output.connection(with: .video) == nil
                            || !fillLight.install(in: captureSession)) {
                        trace.event("camera_fill_light_unavailable", "reason=configuration")
                        captureSession.commitConfiguration()
                        preparedFocalInfo = nil
                        return
                    }
                    if captureSession.canAddOutput(audioOutput) { captureSession.addOutput(audioOutput) }
                    trace.measure("session_preview_delegates") {
                        videoOutput.setSampleBufferDelegate(self, queue: previewQueue)
                        audioOutput.setSampleBufferDelegate(self, queue: previewQueue)
                    }
                    previewSetup.end()
                    if output.isAppleProRAWSupported { output.isAppleProRAWEnabled = true }
                    self.configurePhotoDelivery(output: output, device: device, mode: modeDesired, photosAuthorized: photosAuthorized)
                    // Register optional controls with a stopped graph. Adding the
                    // first control to a running session can interrupt frame delivery.
                    if let info, captureSession.inputs.contains(where: { $0 === videoInput }),
                       intent.withLock({ $0.permitsStart(token) }) {
                        controls?.install(in: captureSession, device: device, focalInfo: info, initialFocal: initialFocal)
                    }
                } catch {
                    trace.event("session_configuration_error", Diagnostics.errorFields(error))
                    Log.session.error("session_setup_error error=\(error.localizedDescription, privacy: .public)")
                }

                trace.measure("session_commit_configuration") { captureSession.commitConfiguration() }
                Log.session.info("session_configuration_done ms=\(Log.ms(since: configurationStarted)) preview_proxy=\(videoOutput.deliversPreviewSizedOutputBuffers)")
                guard intent.withLock({ $0.permitsStart(token) }) else { return }
                self.shutterAudio.configure(recording: Self.audioInput(in: captureSession) != nil, output: output)
                let startTimer = Log.perf("session_start_running", logger: Log.session)
                trace.measure("session_start_running") { captureSession.startRunning() }
                startTimer.end()
                // Reuse the initial-focal snapshot unless AVFoundation renegotiated its format.
                // Device metadata reads stay on the hardware queue in either case.
                if focalFormat !== device.activeFormat || preparedFocalInfo == nil {
                    preparedFocalInfo = trace.measure("session_focal_info_refresh") {
                        DeviceFocalInfo.from(virtualDevice: device, nativeMainOnly: fillConfiguration != nil)
                    }
                }
                trace.event("session_output_ready", "running=\(captureSession.isRunning) inputs=\(captureSession.inputs.count) outputs=\(captureSession.outputs.count) photo=\(output.maxPhotoDimensions.width)x\(output.maxPhotoDimensions.height) live_supported=\(output.isLivePhotoCaptureSupported) live=\(output.isLivePhotoCaptureEnabled) preset=\(captureSession.sessionPreset.rawValue) preview_auto=\(videoOutput.automaticallyConfiguresOutputBufferDimensions) preview_proxy=\(videoOutput.deliversPreviewSizedOutputBuffers)")
                trace.event("camera_configuration_snapshot", "generation=\(token) stabilization=\(videoOutput.connection(with: .video)?.activeVideoStabilizationMode.rawValue ?? -1) \(Self.deviceDiagnosticFields(device))")
                Log.session.info("session_started running=\(captureSession.isRunning) inputs=\(captureSession.inputs.count) outputs=\(captureSession.outputs.count) max_dims=\(output.maxPhotoDimensions.width)x\(output.maxPhotoDimensions.height)")
                // HDR 预览能力探测（只读，不改变交付格式）：预览底图与成片计算摄影的差距
                // （预览所见即所得的剩余缺口）要靠 HDR 预览收敛，落地 EDR 渲染分支前需要
                // 真机事实。两条路径按 SDK 头文件区分：10-bit HLG BT.2020（常开 HDR，需解锁
                // 现在主动锁定的 sRGB 色彩空间 + 10-bit 双平面交付格式 + 渲染器 HLG 解码）；
                // 8-bit EDR 流融合（device.isVideoHDREnabled，半帧率翻倍的代价）。探测三项：
                // 交付格式支持列表、当前 format 的 EDR 能力、系统自动 EDR 的实际状态。
                let availableFormats = Set(videoOutput.availableVideoPixelFormatTypes)
                let hdrFormats: [OSType] = [
                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                ]
                let format10BitAvailable = hdrFormats.contains { availableFormats.contains($0) }
                trace.event("preview_hdr_probe", "format_10bit=\(format10BitAvailable) format_edr_supported=\(device.activeFormat.isVideoHDRSupported) device_edr_auto=\(device.isVideoHDREnabled)")
            }
        }

        if let completed = hardwareCompletedAt.withLock({ $0 }) {
            trace.event("session_main_actor_return", "generation=\(token) wait_ms=\(Diagnostics.milliseconds(since: completed))")
        }
        guard !Task.isCancelled, sessionIntent.withLock({ $0.permitsStart(token) }) else {
            trace.event("session_configuration_discarded", "generation=\(token)")
            return
        }
        if graph.fillLight != nil,
           !captureSession.isRunning || configuredFocalInfo == nil || !device.isTorchAvailable
               || output.connection(with: .video)?.isActive != true
               || videoOutput.connection(with: .video)?.isActive != true {
            trace.event("camera_fill_light_unavailable", "reason=session_start")
            await configureAndStartSession(token: token, allowsFillLight: false)
            return
        }
        guard captureSession.isRunning, let configuredFocalInfo else {
            setReadiness(.failed)
            return
        }
        if graph.fillLight != nil { trace.event("camera_fill_light_session_ready") }
        setReadiness(.waitingForFirstFrame)
        usesPreviewProxyBuffers = videoOutput.deliversPreviewSizedOutputBuffers

        // Back on MainActor — bind presentation state to the configured graph.
        let rotationSetup = trace.span("main_rotation_setup")
        let photoOutput = graph.photo
        currentVideoInput = captureSession.inputs.first as? AVCaptureDeviceInput
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        observeCaptureRotationAngle()
        rotationSetup.end()
        updateLivePhotoBuffer()

        updateLivePhotoCaptureState(reason: "session_ready")
        updateRAWCaptureState()
        if Self.supportsHDRCapture(on: device, output: photoOutput) {
            Self.cachedHDRCaptureSupport = true
        }
        usesDeferredPhotoDelivery = photoOutput.isAutoDeferredPhotoDeliveryEnabled
        rawFormatsObservation = photoOutput.observe(\.isAppleProRAWEnabled, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.updateRAWCaptureState() }
        }

        focalInfo = configuredFocalInfo
        syncCurrentFocalLength(focalInfo.options.first(where: { $0 == currentFocalLength }) ?? focalInfo.defaultOption)

        // 初始 zoom 已在 sessionQueue 配置阶段设好（setInitialFocalLength），这里不再重复
        // applyFocalLength（会多发一次 ramp）。仅同步 MainActor 上的 currentZoomFactor 反映已生效的
        // zoom，让 UI 的焦距条立刻准。
        currentZoomFactor = focalInfo.virtualZoomFactor(for: currentFocalLength)
        lastObservedDeviceZoom = device.videoZoomFactor
        configTimer.end("zoom=\(String(format: "%.2f", currentZoomFactor))x")

        #if DEBUG
        // 默认 Debug 也不刷 70+ 行。需要设备诊断时在 Scheme 环境变量加入
        // JUSTSHOOT_LENS_DUMP=1；Release 编译时整个分支不存在。
        if ProcessInfo.processInfo.environment["JUSTSHOOT_LENS_DUMP"] == "1" {
            let args = CameraDeviceDiagnostics.Snapshot(
                device: device,
                focalInfo: focalInfo,
                photoOutput: photoOutput,
                videoDataOutput: videoOutput
            )
            Task.detached(priority: .background) {
                CameraDeviceDiagnostics.dump(args)
            }
        }
        #endif

        // Screen EV is available independently of the hardware Camera Control.
        exposureRange = CameraExposureRange.resolve(device: device)
        let observersSetup = trace.span("main_camera_observers")
        // 一次性绑定 zoom / focus / pressure KVO 到当前设备（swap 后会重绑）
        bindDeviceObservers(to: device)

        // 场景变化时自动恢复连续对焦/曝光（subjectArea 通知不随设备变，绑一次即可）
        subjectAreaObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.subjectAreaDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.restoreContinuousFocus()
            }
        }

        // Scene lifecycle owns background stop/restart. Other AVFoundation interruptions
        // (e.g. camera in use by another client) wait for interruptionEnded.
        // NotificationCenter waits for a queue-based observer to return. The
        // hardware posting thread must be free to finish start/stop while UIKit
        // is servicing the lifecycle change on the main thread.
        let observedSession = ObjectIdentifier(captureSession)
        sessionInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] note in
            // 在 nonisolated 闭包里提取 Sendable 值（Int），不要把 Notification 跨 Task 边界发——
            // Swift 6 strict concurrency 会报 "sending 'note' risks causing data races"。
            let generation = self?.diagnosticGeneration
            let reason = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int ?? -1
            Task { @MainActor in
                guard let self, self.session.map(ObjectIdentifier.init) == observedSession, self.isCameraVisible else { return }
                let shouldWait = self.sessionIntent.withLock {
                    $0.generation == generation && $0.interrupt(reason: AVCaptureSession.InterruptionReason(rawValue: reason))
                }
                self.diagnostics.event("session_interrupted", "reason=\(reason) waiting_for_end=\(shouldWait)")
                guard shouldWait else { return }
                let fillLight = self.graph?.fillLight
                self.sessionQueue.async { [shutterAudio = self.shutterAudio] in
                    fillLight?.reset()
                    shutterAudio.stop()
                }
                self.finishLivePhotoRecording()
                self.cancelEntryPreparation()
                self.cancelUnexposedCapture()
                self.lensSettleTask?.cancel()
                self.lensSettleTask = nil
                self.beginCameraPreparation()
                Log.session.info("session_was_interrupted reason=\(reason)")
            }
        }
        sessionInterruptionEndedObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.interruptionEndedNotification,
            object: captureSession,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.session.map(ObjectIdentifier.init) == observedSession,
                      self.sessionIntent.withLock({ $0.endInterruption() }) else { return }
                self.diagnostics.event("session_interruption_ended")
                Log.session.info("session_interruption_ended → resume")
                self.resumeSessionIfPossible()
            }
        }
        sessionRuntimeErrorObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification,
            object: captureSession,
            queue: nil
        ) { [weak self, weak captureSession] note in
            guard let self, let captureSession else { return }
            let generation = self.diagnosticGeneration
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let cause = error?.userInfo[NSUnderlyingErrorKey] as? NSError
            let fields = "code=\(error?.code ?? -1) underlying_domain=\(cause?.domain ?? "none") underlying_code=\(cause?.code ?? 0)"
            // Sample after any in-progress start/stop. A late notification alone cannot
            // tell us whether AVFoundation has already resumed delivering frames.
            Self.hardwareQueue.async { [weak self] in
                let running = captureSession.isRunning
                self?.diagnostics.event("session_runtime_error", "generation=\(generation) running=\(running) \(fields)")
                Log.session.error("session_runtime_error \(fields, privacy: .public) running=\(running)")
                Task { @MainActor [weak self] in
                    guard let self, let graph = self.graph, graph.session === captureSession,
                          self.isCameraVisible, self.sessionConfigured,
                          UIApplication.shared.applicationState != .background,
                          let token = self.sessionIntent.withLock({
                              $0.recoverStoppedSession(generation: generation, isRunning: running)
                          }) else { return }
                    self.beginEntryPreparation(generation: token)
                    await self.resumeConfiguredSession(graph, generation: token)
                }
            }
        }

        observersSetup.end()
        // 上一轮 session 的对齐状态（旧 PTS/上限）不跨周期复用
        cropCeilingSync.withLock { $0.reset() }
        updateActiveConstituentZoomCeiling()
        // 与 setInitialFocalLength 内的设备侧归零对应：冷启动 UI 状态也回 0
        exposureApplication.withLock { $0.reset() }
        exposureBias = 0
        beginLensSwitch(zoom: currentZoomFactor, zslGraceMs: 250, maxWaitMs: 600)
        sessionConfigured = true
        applyVideoOrientationToOutputs()
        updateLivePhotoBuffer()
        trace.event("camera_configuration_complete", "generation=\(token)")

        reconcilePhotoDelivery()
        // 流式期**首次** device.lockForConfiguration 会阻塞调用线程数百 ms（系统等采集
        // 管线到安全配置点）——用户第一次切焦距/压力调帧率时「点了没反应、随后才动」的
        // 冷启动成本就来自这里。会话刚起跑、用户尚未交互，在 sessionQueue 上预付。
        //
        // 只做同值写入不够（2026-10-08 真机日志实锤）：同值写不触发任何 zoom 变更条件，
        // `.restricted+[.videoZoomChanged]` 的 constituent 重评估 + 流式期首次 ramp 下发
        // 这条真正的大头（首次 focal_hardware_apply 735ms vs 之后 1-3ms，预览停帧 ~1.9s）
        // 只有真实的 zoom 变更才会走到——账单落在用户第一次切焦距上。这里做**出-回微
        // ramp**（±0.02 = 0.7% 视野，随即直接写回瞬时归位）：把首次变更的全套成本付在
        // 入场门控（entryPreparation）放行之前，用户不可见；快门在 ready 前被 gate，
        // ZSL ring 不会流出脏帧。
        if let device = videoCaptureDevice {
            let warmTrace = diagnostics
            let warmIntent = sessionIntent
            sessionQueue.async { [weak self] in
                guard let manager = self, warmIntent.withLock({ $0.permitsStart(token) }) else { return }
                let warming = warmTrace.span("device_config_warmup", "")
                var status = "fallback"
                defer {
                    let completedAt = ProcessInfo.processInfo.systemUptime
                    let completedStatus = status
                    Task { @MainActor in
                        manager.entryDeviceConfigurationFinished(generation: token,
                            completedAt: completedAt, status: completedStatus)
                    }
                }
                do {
                    try device.lockForConfiguration()
                    guard warmIntent.withLock({ $0.permitsStart(token) }) else {
                        device.unlockForConfiguration()
                        status = "superseded"
                        warming.end("superseded")
                        return
                    }
                    _ = Self.applyConstituentSwitchingPolicy(to: device)
                    let base = device.videoZoomFactor
                    let maxZoom = device.activeFormat.videoMaxZoomFactor
                    if fillConfiguration == nil {
                        device.ramp(toVideoZoomFactor: min(maxZoom, base + 0.02), withRate: 32)
                        device.unlockForConfiguration()
                        // 直接写回目标值：取消 ramp 并瞬时归位
                        try device.lockForConfiguration()
                        device.videoZoomFactor = base
                    }
                    device.unlockForConfiguration()
                    status = "ok"
                    warming.end("ok", "zoom=\(device.videoZoomFactor)")
                } catch {
                    warming.end("failed", Diagnostics.errorFields(error))
                }
            }
        } else {
            entryDeviceConfigurationFinished(generation: token,
                completedAt: ProcessInfo.processInfo.systemUptime, status: "missing_device_fallback")
        }
        // Queue the lens warmup first. The still template and microphone still
        // gate capture and can finish after the viewfinder has opened.
        prepareForFirstCapture()
        reconcileAudioInput()
        promoteReadinessIfPossible()
    }

    /// 用与 `capturePhoto` 完全一致的 codec / dims / quality settings 预热 photo pipeline。
    /// settings 必须与真实拍摄完全匹配，否则系统按"模板未命中"重走冷启动路径。
    private func prepareForFirstCapture() {
        guard let output = graph?.photo else { return }
        // Entry waits for the current flash mode, rather than allocating every mode. Live
        // capture support and its audio graph are prepared separately with the session.
        let selectedFlash = flashMode
        let generation = diagnosticGeneration
        let intent = sessionIntent
        let trace = diagnostics
        sessionQueue.async { [weak self] in
            guard intent.withLock({ $0.permitsStart(generation) }) else { return }
            let settings = output.availablePhotoCodecTypes.contains(.hevc)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
                : AVCapturePhotoSettings()
            settings.maxPhotoDimensions = output.maxPhotoDimensions
            settings.photoQualityPrioritization = CameraCapturePolicy.qualityPrioritization(supportedMax: output.maxPhotoQualityPrioritization)
            settings.flashMode = selectedFlash.captureMode(supportedModes: output.supportedFlashModes)
            output.setPreparedPhotoSettingsArray([settings]) { prepared, error in
                trace.event("camera_entry_photo_template", "generation=\(generation) prepared=\(prepared) fallback_to_system_ready=\(error != nil || !prepared)")
                if let error {
                    Log.session.error("photo_pipeline_prepare_failed error=\(error.localizedDescription, privacy: .public)")
                } else {
                    Log.session.info("photo_pipeline_prepared ready=\(prepared) templates=1")
                }
                Task { @MainActor in
                    guard let self, intent.withLock({ $0.permitsStart(generation) }) else { return }
                    var next = self.entryPreparation
                    // Preallocation is an optimization; failure can still use the normal
                    // capture path, whose native readiness is an independent requirement.
                    next.preparedPhotoTemplate(generation: generation)
                    self.publishEntry(next)
                    self.refreshEntryReadiness()
                }
            }
        }
    }

    /// Rank compatible formats by the still size available in the starting mode.
    /// Look at the other mode next to keep both modes on the same format when possible.
    nonisolated private func applyBestFormatAndModes(on device: AVCaptureDevice, allowsDeferredDelivery: Bool,
                                                     preferredFormat: AVCaptureDevice.Format? = nil) {
        let candidates = preferredFormat.map { [$0] } ?? device.formats.filter { fmt in
            let d = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
            guard d.width > 0, d.height > 0 else { return false }
            let aspect = Float(d.width) / Float(d.height)
            let supports30 = fmt.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30.0 && $0.maxFrameRate >= 30.0 }
            return abs(aspect - 4.0 / 3.0) < 0.02 && supports30
        }

        func score(_ format: AVCaptureDevice.Format) -> (Int64, Int64) {
            let dimensions = format.supportedMaxPhotoDimensions
            return (CameraCapturePolicy.automaticPhotoFormatScore(from: dimensions, allowsDeferredDelivery: allowsDeferredDelivery),
                CameraCapturePolicy.automaticPhotoFormatScore(from: dimensions, allowsDeferredDelivery: !allowsDeferredDelivery))
        }
        let bestFormat = candidates.max { lhs, rhs in
            let lp = score(lhs), rp = score(rhs)
            if lp != rp { return lp < rp }
            // Tiebreaker：video dim（保高分辨率预览）
            let l = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let r = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            return Int(l.width) * Int(l.height) < Int(r.width) * Int(r.height)
        }

        do {
            try device.lockForConfiguration()
            if let bestFormat {
                let current = device.activeFormat
                let keepCurrent = candidates.contains(where: { $0 === current }) &&
                    score(current) == score(bestFormat)
                let fmt = keepCurrent ? current : bestFormat
                let newDims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                if device.activeFormat !== fmt {
                    device.activeFormat = fmt
                    let photoCaps = fmt.supportedMaxPhotoDimensions
                        .map { "\($0.width)x\($0.height)" }
                        .joined(separator: ",")
                    Log.session.info("active_format_set device=\(device.localizedName, privacy: .public) dims=\(newDims.width)x\(newDims.height) photo_caps=[\(photoCaps, privacy: .public)]")
                }
            }
            // 锁 sRGB：胶片 LUT 是按 sRGB 训练的，跳过 P3→sRGB 转换路径让色彩更稳定可预测。
            // supportedColorSpaces 几乎所有 format 都包含 sRGB，找不到就保持默认。
            if device.activeFormat.supportedColorSpaces.contains(.sRGB),
               device.activeColorSpace != .sRGB {
                device.activeColorSpace = .sRGB
                Log.session.info("color_space_set device=\(device.localizedName, privacy: .public) space=sRGB")
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            // 关键：smoothAutoFocus 必须关。这是视频录制专用优化（让镜组移动平滑、避免观感突兀），
            // 代价是 AF 收敛"慢慢爬"。叠加 ZSL + ResponsiveCapture 时——系统从 buffered 帧中选一帧交付——
            // buffered 帧永远落在 AF 过渡途中，出片永远差一点。Apple 默认就是 false，iPhone Camera 也保持
            // false 才能在 still capture 上拿到真正的"已锁焦"buffered 帧。
            if device.isSmoothAutoFocusSupported {
                device.isSmoothAutoFocusEnabled = false
            }
            device.isSubjectAreaChangeMonitoringEnabled = true

            // Apply an exposure cap before focal configuration sets the exact focal-length cap.
            let formatMin = device.activeFormat.minExposureDuration
            let formatMax = device.activeFormat.maxExposureDuration
            device.activeMaxExposureDuration = CameraCapturePolicy.exposureDurationCap(
                focalMm: 30, minimum: formatMin, maximum: formatMax)

            let ranges = device.activeFormat.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
            if let targetFPS = CameraPerformancePolicy.frameRate(in: ranges) {
                let fps = preferredFormat == nil ? targetFPS : 30
                nominalFPSLock.withLock { $0 = fps }
                device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
                device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            }

            device.unlockForConfiguration()
        } catch {
            Log.session.error("apply_format_lock_failed device=\(device.localizedName, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated private func configurePhotoDelivery(output: AVCapturePhotoOutput, device: AVCaptureDevice,
                                                   mode: PhotoCaptureMode, photosAuthorized: Bool) {
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        let (selected, deferred) = CameraCapturePolicy.photoDelivery(from: supported,
            deferredDeliverySupported: output.isAutoDeferredPhotoDeliverySupported,
            photosAuthorized: photosAuthorized, mode: mode)
        if output.isAutoDeferredPhotoDeliveryEnabled != deferred { output.isAutoDeferredPhotoDeliveryEnabled = deferred }
        if let selected, selected.width != output.maxPhotoDimensions.width
            || selected.height != output.maxPhotoDimensions.height {
            output.maxPhotoDimensions = selected
        }
        let supportedText = supported.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
        let selectedText = selected.map { "\($0.width)x\($0.height)" } ?? "none"
        let reason = selected == nil ? "no_supported_4_3_dimensions" : "largest_supported"
        diagnostics.event("photo_dimensions_selected", "supported=[\(supportedText)] selected=\(selectedText) deferred=\(deferred) mode=\(mode.rawValue) reason=\(reason)")
    }

    /// A preview-only stabilization transform can move/crop the viewfinder without
    /// applying the same transform to the still. Keep its framing fixed; native
    /// optical stabilization and photo processing remain owned by the camera.
    nonisolated private func applyPreviewStabilization(output: AVCaptureVideoDataOutput, device: AVCaptureDevice) {
        guard let conn = output.connection(with: .video) else {
            Log.session.info("📷 stabilization_skip reason=no_video_connection device=\(device.localizedName, privacy: .public)")
            return
        }
        conn.preferredVideoStabilizationMode = .off
        Log.session.info("preview_stabilization_applied preferred=off active=\(conn.activeVideoStabilizationMode.rawValue)")
    }

    /// Keep zoom-driven physical switching without scene-driven fallback at a fixed zoom.
    /// The helper avoids rewriting an unchanged policy and explicitly unlocks per-device locks.
    nonisolated private static func applyConstituentSwitchingPolicy(to device: AVCaptureDevice) -> String {
        CameraConstituentSwitchingPolicy.applyRestricted(to: device)
    }

    /// Optional iOS 27 per-device lock. The supported system path remains usable when
    /// this capability is unavailable; the diagnostic result explains each skip.
    nonisolated private static func lockTeleConstituent(_ tele: AVCaptureDevice, on device: AVCaptureDevice,
        permitsRequest: @Sendable () -> Bool) -> String {
        guard #available(iOS 27.0, *) else { return "unsupported_os" }
        guard device.isPrimaryConstituentDeviceSwitchingBehaviorLockedWithDeviceSupported else { return "unsupported_device" }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            guard permitsRequest() else { return "superseded" }
            guard !device.isRampingVideoZoom else { return "ramping" }
            guard device.constituentDevices.contains(where: { $0 === tele }) else { return "target_not_member" }
            guard device.isPrimaryConstituentDeviceSwitchingBehaviorLockedWithDeviceSupported else { return "unsupported_device" }
            if device.primaryConstituentDeviceSwitchingBehavior == .locked,
               device.activePrimaryConstituent === tele { return "already_locked_target" }
            device.setPrimaryConstituentDeviceSwitchingBehaviorLockedWith(tele)
            return "locked"
        } catch {
            Log.session.error("tele_lock_failed error=\(error.localizedDescription, privacy: .public)")
            return "lock_failed"
        }
    }

    private func scheduleTeleLockAfterSettle() {
        let focalSequence = applyFocalToken
        let generation = diagnosticGeneration
        let target = focalInfo.constituent(for: currentFocalLength)
        let tele = focalInfo.teleConstituent
        let device = videoCaptureDevice
        var lockSupported = false
        var reason = "unsupported_os"
        let mapping = focalInfo.constituents.map {
            "\($0.device.deviceType.rawValue):\($0.nativeMm):\($0.virtualZoomRange.lowerBound)-\($0.virtualZoomRange.upperBound)"
        }.joined(separator: ",")
        defer {
            diagnostics.event("focal_tele_lock_decision",
                "focal_seq=\(focalSequence) generation=\(generation) focal_mm=\(currentFocalLength.rawValue) reason=\(reason) lock_supported=\(lockSupported) behavior=\(device.map { String(describing: $0.primaryConstituentDeviceSwitchingBehavior) } ?? "none") target=\(target?.device.deviceType.rawValue ?? "none") tele=\(tele?.device.deviceType.rawValue ?? "none") mapping=[\(mapping)] \(device.map(Self.deviceDiagnosticFields) ?? "device=none")")
        }
        guard #available(iOS 27.0, *) else { return }
        guard let device else { reason = "no_device"; return }
        lockSupported = device.isPrimaryConstituentDeviceSwitchingBehaviorLockedWithDeviceSupported
        guard lockSupported else { reason = "unsupported_device"; return }
        guard let tele else { reason = "no_tele_mapping"; return }
        guard let target else { reason = "no_target_mapping"; return }
        guard target.device === tele.device else { reason = "target_not_tele"; return }
        guard let targetZoom = lensCaptureGate.targetZoom,
              tele.virtualZoomRange.contains(targetZoom) else { reason = "target_zoom_out_of_range"; return }
        if device.primaryConstituentDeviceSwitchingBehavior == .locked,
           device.activePrimaryConstituent === tele.device { reason = "already_locked_target"; return }
        guard permitsFocalRequest(focalSequence, generation: generation) else { reason = "superseded"; return }
        let stamp = CameraLensCaptureGate.RequestStamp(generation: generation, focalSequence: focalSequence)
        guard lastTeleLockAttempt != stamp else { reason = "already_attempted_for_request"; return }
        lastTeleLockAttempt = stamp
        reason = device.primaryConstituentDeviceSwitchingBehavior == .locked ? "replace_other_lock" : "scheduled"
        let activeBefore = device.activePrimaryConstituent?.deviceType.rawValue ?? "none"
        // A lock can change the source after zoom settles. Acknowledge the hardware before
        // starting its own grace, and let source KVO extend that grace if selection arrives later.
        beginLensSwitch(zoom: targetZoom, zslGraceMs: 150, maxWaitMs: 2800, hardwarePending: true)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let state = Self.lockTeleConstituent(tele.device, on: device) {
                self.permitsFocalRequest(focalSequence, generation: generation)
            }
            self.diagnostics.event("focal_tele_lock", "focal_seq=\(focalSequence) generation=\(generation) state=\(state) from=\(activeBefore) \(Self.deviceDiagnosticFields(device))")
            Task { @MainActor [weak self] in
                guard let self, self.permitsFocalRequest(focalSequence, generation: generation),
                      !self.lensCaptureGate.hasFailed else { return }
                // This lock is an optional quality enhancement. A refusal leaves ordinary
                // capture available; it does not require the system to select a specific lens.
                self.lensCaptureGate.hardwareApplied()
                self.evaluateLensSettle()
            }
        }
    }

    /// 在 session config block 内（startRunning 之前）设好初始焦段的虚拟 zoom。
    ///
    /// **为什么在 startRunning 之前设**：让 startRunning 产出的第一帧就来自正确的 constituent，
    /// ZSL ring buffer 从生下来就干净——否则用户在启动早期按快门，AVF 可能从 ring 里挑到启动
    /// 默认 zoom 的帧出片，照片记成错的镜头/焦段。
    ///
    /// 用 `.restricted`（与 applyFocalLength 一致）：设 videoZoomFactor，硬件在
    /// startRunning 时按它选 constituent；固定 zoom 后系统不再做场景驱动的 fallback 换镜头。
    /// 走 nonisolated：从 sessionQueue.async 直接调用，不跨回 MainActor。
    nonisolated private func setInitialFocalLength(on device: AVCaptureDevice, focal: FocalLengthOption,
                                                 info: DeviceFocalInfo) {
        let resolved: FocalLengthOption = info.options.contains(focal) ? focal : info.defaultOption
        guard let target = info.constituent(for: resolved) else {
            Log.session.error("focal_init_lock_no_constituent option=\(resolved.rawValue)")
            return
        }
        let baseZoom = info.virtualZoomFactor(for: resolved)
        // 边界 ε 与 applyFocalLength 一致：targetZoom 恰落在 switchOver 阈值上时，硬件可能选错档
        let needsBoundaryBias = target.virtualZoomRange.lowerBound > 1.0 &&
                                abs(baseZoom - target.virtualZoomRange.lowerBound) < 0.01
        let targetZoom = needsBoundaryBias ? baseZoom + 0.05 : baseZoom

        do {
            try device.lockForConfiguration()
            // constituent 切换策略（见 applyConstituentSwitchingPolicy 头注释）：zoom 必需的切换
            // 不受限，固定 zoom 下禁止场景驱动 fallback。与 zoom 写在同一 lock 块内幂等安全。
            let switchingPolicy = Self.applyConstituentSwitchingPolicy(to: device)
            device.videoZoomFactor = targetZoom
            // 重开相机的 EV 重置（iPhone 相机同款语义）：bias 是设备级状态，会跨
            // stopRunning 存活——新会话一律归零。
            device.setExposureTargetBias(0) { _ in }
            // 安全快门也在此处一并下，避免 startRunning 后第一帧 AE 跑到 1s 上限
            let safeShutter = self.exposureDurationCap(focalMm: resolved.rawValue, format: device.activeFormat)
            device.activeMaxExposureDuration = safeShutter
            device.unlockForConfiguration()
            Log.session.info("focal_init_at_config option=\(resolved.rawValue)mm zoom=\(String(format: "%.2f", targetZoom)) policy=\(switchingPolicy, privacy: .public) target=\(target.device.localizedName, privacy: .public)")
        } catch {
            Log.session.error("focal_init_lock_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    /// 把 zoom / focus / pressure / activePrimaryConstituent KVO 绑到 capture device。
    /// 虚拟设备架构下整个 session 生命周期内 device 实例不变，只在 configureAndStartSession 末尾调一次。
    private func bindDeviceObservers(to device: AVCaptureDevice) {
        let observationEpoch = lensSourceStability.withLock { $0.invalidateObservations() }
        zoomObservation?.invalidate()
        focusObservation?.invalidate()
        pressureObservation?.invalidate()
        constituentObservation?.invalidate()
        whiteBalanceReadingObservation?.invalidate()
        whiteBalanceReadingObservation = device.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] device, _ in
            self?.scheduleAutomaticWhiteBalanceRead(from: device)
        }

        zoomObservation = device.observe(\.videoZoomFactor, options: [.new]) { [weak self] dev, change in
            guard let self, let newZoom = change.newValue else { return }
            let stamp = self.focalRequestStamp()
            let isRamping = dev.isRampingVideoZoom
            self.flowDiagnostics.zoom(Double(newZoom), ramping: isRamping)
            Task { @MainActor in
                guard self.lensSourceStability.withLock({ $0.observationEpoch == observationEpoch }),
                      self.permitsFocalRequest(stamp.focalSequence, generation: stamp.generation) else { return }
                self.currentZoomFactor = newZoom
                self.lastObservedDeviceZoom = CGFloat(newZoom)
                // ramp 推进/停止都戳一下镜头稳定评估（基于设备真值，含 isRampingVideoZoom + zoom 命中）
                self.evaluateLensSettle()
                if isRamping || self.lensCaptureGate.isTransitioning || self.lensCaptureGate.hasFailed { return }
                // 等效焦距按当前活跃 constituent 的原生焦距 + 数字裁切倍率反推（与 virtualZoomFactor
                // 正向同一模型、与 iPhone 原相机一致）。比 primaryNativeMm × zoom 准——后者把最广镜头的
                // 取整标称外推到长焦端会累积误差（200mm 档会被读成 208mm，可能误跳档）。
                let active = self.videoCaptureDevice?.activePrimaryConstituent
                let mm = self.focalInfo.equivalentMm(forZoom: newZoom, activeConstituent: active)
                guard mm > 0 else { return }
                let closest = self.focalInfo.options.min { abs($0.mm - mm) < abs($1.mm - mm) }
                if let closest, closest != self.currentFocalLength {
                    self.syncCurrentFocalLength(closest)
                }
            }
        }

        focusObservation = device.observe(\.isAdjustingFocus, options: [.new]) { [weak self] _, change in
            guard let self, let isAdjusting = change.newValue, !isAdjusting else { return }
            Task { @MainActor in
                self.onFocusCompleted()
            }
        }

        pressureObservation = device.observe(\.systemPressureState, options: [.new]) { [weak self] dev, _ in
            guard let self else { return }
            let level = dev.systemPressureState.level
            self.sessionQueue.async {
                self.adjustFrameRateForPressure(device: dev, level: level)
            }
        }

        // Source selection may complete after zoom settles. Any physical source change starts
        // a fresh ZSL grace; it never requires a particular lens or revives a failed request.
        constituentObservation = device.observe(\.activePrimaryConstituent, options: [.old, .new]) { [weak self] dev, change in
            guard let self else { return }
            let oldID = change.oldValue.flatMap { $0?.uniqueID }
            let newID = change.newValue.flatMap { $0?.uniqueID }
            guard oldID != newID else { return }
            let stamp = self.focalRequestStamp()
            guard self.permitsFocalRequest(stamp.focalSequence, generation: stamp.generation),
                  self.lensSourceStability.withLock({
                      $0.record(stamp: stamp, observationEpoch: observationEpoch,
                          at: ProcessInfo.processInfo.systemUptime)
                  }) else { return }
            let logName = change.newValue.flatMap { $0?.localizedName } ?? "nil"
            self.diagnostics.event("focal_constituent_changed", "focal_seq=\(stamp.focalSequence) generation=\(stamp.generation) \(Self.deviceDiagnosticFields(dev))")
            Task { @MainActor in
                guard self.lensSourceStability.withLock({ $0.observationEpoch == observationEpoch }),
                      self.permitsFocalRequest(stamp.focalSequence, generation: stamp.generation) else { return }
                if self.activeConstituentName != logName {
                    self.activeConstituentName = logName
                    Log.session.info("constituent_active_changed name=\(logName, privacy: .public)")
                }
                self.updateActiveConstituentZoomCeiling()
                if self.lensCaptureGate.sourceDidChange(stamp: stamp) {
                    self.diagnostics.event("focal_source_grace", "focal_seq=\(stamp.focalSequence) generation=\(stamp.generation) grace_ms=150")
                    self.pollLensSettle(maxWaitMs: 2800, preservingDeadline: true)
                }
                self.evaluateLensSettle()
            }
        }
    }

    /// 解析当前活跃 constituent 的区间上限（预览流取景钳制点）。活跃镜头不属于任何
    /// 已知 constituent（物理设备等边缘情况）时设为无界——禁用扩展裁切，行为与原始流一致。
    /// 只更新 KVO 侧登记值；渲染侧上限由 cropCeilingSync 在帧流断裂处对齐生效。
    private func updateActiveConstituentZoomCeiling() {
        let previous = activeConstituentZoomCeiling
        if let active = videoCaptureDevice?.activePrimaryConstituent,
           let range = focalInfo.constituents.first(where: { $0.device === active })?.virtualZoomRange {
            activeConstituentZoomCeiling = range.upperBound
        } else {
            activeConstituentZoomCeiling = .greatestFiniteMagnitude
        }
        if activeConstituentZoomCeiling != previous {
            let ceiling = activeConstituentZoomCeiling
            // 换轨超时随切换策略自适应：.restricted 无缝切换（帧流不断裂）用短超时，
            // 否则上限升向的滞留窗口产生 zoom/旧上限 的虚假裁切——35mm 显示成 ~50mm、
            // 超时换轨再跳回，即「画面大小来回切换」（2026-10-08 真机日志实锤）。
            // .auto 停帧切换保持长超时：断裂信号才是换轨点，超时只兜底无缝假想情形。
            let behavior = videoCaptureDevice?.primaryConstituentDeviceSwitchingBehavior
            let acceptTimeout = behavior == .restricted
                ? PreviewCropCeilingSynchronizer.seamlessAcceptTimeoutSeconds
                : PreviewCropCeilingSynchronizer.stallingAcceptTimeoutSeconds
            cropCeilingSync.withLock {
                $0.kvCeilingDidChange(to: ceiling, at: ProcessInfo.processInfo.systemUptime, acceptTimeout: acceptTimeout)
            }
            diagnostics.event("preview_stream_ceiling",
                "ceiling=\(ceiling.isFinite ? String(format: "%.2f", ceiling) : "unbounded") lens=\(activeConstituentName) accept_ms=\(Int(acceptTimeout * 1_000))")
        }
    }

    /// Ordinary scaled video already carries device zoom. Only an automatically
    /// negotiated proxy fallback may use the legacy, frame-aligned compensation.
    func previewZoomCrop() -> CGFloat {
        ExtendedPreviewZoom.cropFactor(zoom: lastObservedDeviceZoom,
            streamCeiling: cropCeilingSync.withLock { $0.renderCeiling }, usesPreviewProxy: usesPreviewProxyBuffers)
    }

    /// 根据系统压力等级动态调整预览帧率，防止过热降频
    nonisolated private func adjustFrameRateForPressure(device: AVCaptureDevice, level: AVCaptureDevice.SystemPressureState.Level) {
        diagnostics.event("camera_pressure_changed", "level=\(level.rawValue)")
        let currentNominal = nominalFPSLock.withLock { $0 }
        let adjustedFPS: Double
        if level == .nominal || level == .fair {
            adjustedFPS = currentNominal
        } else if level == .serious {
            adjustedFPS = min(currentNominal, 30.0)
        } else {
            // .critical, .shutdown, or unknown
            adjustedFPS = 24.0
        }

        let ranges = device.activeFormat.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate }
        guard let supportedFPS = CameraPerformancePolicy.frameRate(in: ranges, ceiling: adjustedFPS) else { return }
        do {
            try device.lockForConfiguration()
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(supportedFPS))
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(supportedFPS))
            device.unlockForConfiguration()
            Log.session.info("pressure_adjusted fps=\(Int(supportedFPS))")
            diagnostics.event("camera_pressure_applied", "fps=\(supportedFPS)")
        } catch {
            Log.session.error("pressure_adjust_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 8. 镜头切换（.restricted 策略）+ 安全快门

    /// Reads only. Never call the custom-gains or temperature/tint setters on a virtual camera.
    nonisolated private func scheduleAutomaticWhiteBalanceRead(from device: AVCaptureDevice) {
        let generation = diagnosticGeneration
        guard sessionIntent.withLock({ $0.permitsStart(generation) }),
              whiteBalanceReadingGate.withLock({ $0.begin(at: ProcessInfo.processInfo.systemUptime) }) else { return }
        sessionQueue.async { [weak self] in
            guard let self else { return }
            var awaitingPublication = false
            defer { if !awaitingPublication { self.whiteBalanceReadingGate.withLock { $0.finish() } } }
            guard self.sessionIntent.withLock({ $0.permitsStart(generation) }) else { return }
            let gains = device.deviceWhiteBalanceGains
            // Zero/invalid startup gains would raise an Objective-C exception in the converter.
            guard CameraWhiteBalancePolicy.canReadGains(red: gains.redGain, green: gains.greenGain,
                blue: gains.blueGain, maximum: device.maxWhiteBalanceGain) else { return }
            let values = device.temperatureAndTintValues(for: gains)
            guard let reading = CameraWhiteBalanceReading(temperature: values.temperature, tint: values.tint) else { return }
            awaitingPublication = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.whiteBalanceReadingGate.withLock { $0.finish() } }
                guard self.isCameraVisible, !self.isExposing,
                      self.sessionIntent.withLock({ $0.permitsStart(generation) }),
                      self.automaticWhiteBalanceReading != reading else { return }
                self.automaticWhiteBalanceReading = reading
                self.diagnostics.event("auto_white_balance_reading", "kelvin=\(reading.temperature) tint=\(reading.tint) source=camera")
            }
        }
    }

    var livePhotoBufferStatistics: LivePhotoRollingBuffer.Statistics { livePhotoBuffer.statistics }

    private func updateLivePhotoBuffer() {
        guard isCameraVisible, sessionConfigured, !sessionInterrupted, sessionIntent.withLock({ $0.wantsRunning }) else { return }
        livePhotoBuffer.setEnabled(livePhotoCaptureDesired || inFlightCaptures.values.contains(where: \.expectsLiveMovie),
            audio: includesLiveAudio || inFlightCaptures.values.contains(where: \.includesLiveAudio))
    }

    private func finishLivePhotoRecording() {
        if inFlightCaptures.values.contains(where: \.expectsLiveMovie) { livePhotoBuffer.seal() }
        else { livePhotoBuffer.setEnabled(false) }
    }

    private func updateLivePhotoCaptureState(reason: String) {
        let state = LivePhotoCaptureState(supported: sessionConfigured && LivePhotoEncoderConfiguration.isSupported,
            enabled: livePhotoCaptureDesired && livePhotoBuffer.isReady)
        if state != livePhotoCaptureState {
            livePhotoCaptureState = state
            let buffer = livePhotoBuffer.statistics
            diagnostics.event("live_photo_state", "reason=\(reason) supported=\(state.supported) enabled=\(state.enabled) source=scaled_video encoded=\(buffer.encodedFrames) dropped=\(buffer.droppedFrames) max_pending=\(buffer.maximumPendingFrames) max_encode_ms=\(buffer.maximumEncodeMilliseconds)")
        }
    }

    private func updateRAWCaptureState() {
        let format = graph.flatMap {
            CameraRAWCapturePolicy.format(output: $0.photo, zoom: videoCaptureDevice?.videoZoomFactor ?? 0)
        }
        if format != rawCaptureFormat { rawCaptureFormat = format }
    }

    var directHDRCaptureFormat: CameraRAWFormat? {
        guard let format = rawCaptureFormat, format.kind == .appleProRAW,
              let device = videoCaptureDevice, let photoOutput = graph?.photo,
              CameraCapturePolicy.hdrPhotoDimensions(from: device.activeFormat.supportedMaxPhotoDimensions,
                outputMaximum: photoOutput.maxPhotoDimensions) != nil else { return nil }
        return format
    }

    /// Hardware state, not localized names or identifiers. Called only at configuration/zoom boundaries.
    nonisolated private static func deviceDiagnosticFields(_ device: AVCaptureDevice) -> String {
        let dimensions = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let gains = device.deviceWhiteBalanceGains
        let duration = device.activeVideoMinFrameDuration.seconds
        return "device=\(device.deviceType.rawValue) constituent=\(device.activePrimaryConstituent?.deviceType.rawValue ?? "none") " +
            "zoom=\(String(format: "%.3f", Double(device.videoZoomFactor))) ramping=\(device.isRampingVideoZoom) format=\(dimensions.width)x\(dimensions.height) " +
            "fov=\(device.activeFormat.videoFieldOfView) binned=\(device.activeFormat.isVideoBinned) fps=\(duration > 0 ? 1 / duration : 0) " +
            "iso=\(device.iso) iso_max=\(device.activeFormat.maxISO) exposure_ms=\(device.exposureDuration.seconds * 1_000) exposure_cap_ms=\(device.activeMaxExposureDuration.seconds * 1_000) ev=\(device.exposureTargetBias) exposure_offset=\(device.exposureTargetOffset) adjusting_ae=\(device.isAdjustingExposure) adjusting_af=\(device.isAdjustingFocus) " +
            "wb=\(gains.redGain),\(gains.greenGain),\(gains.blueGain) pressure=\(device.systemPressureState.level.rawValue)"
    }

    // MARK: 就绪谓词（单一真相）+ 镜头稳定状态机
    //
    // 「能不能拍」不再是被多处回调翻转的布尔标志，而是对设备真值的派生谓词。两层语义分开：
    //   - isCaptureAvailable：session + connection 这类「根本能力」。CameraView 快门入口读它，
    //     false 时静默忽略 tap（权限未授予 / 未配置 / 已离开）。镜头切换中仍为 true（tap 该等、不该丢）。
    //   - isReadyToCapture：在前者基础上再要求镜头到位 + ZSL grace。capturePhoto 内部 await 它。
    // P1（connection）、P2（ramp/zoom）都被收进这两处判定，任何调用方都不可能漏条件。

    /// 根本可用性：session 已配置 + photo connection active。无 active connection 时
    /// photoOutput.capturePhoto 会抛 NSException 崩溃（Obj-C 异常无法 catch），用它在入口兜住。
    var isCaptureAvailable: Bool {
        sessionConfigured && !photoDeliveryConfigurationPending && !photoDeliveryReconciliationPending
            && (graph?.photo.connection(with: .video)?.isActive == true)
    }

    /// 完全就绪：根本可用 + 镜头到位 + ZSL grace 走完。capturePhoto 内部 await 它。
    var isReadyToCapture: Bool {
        guard isCaptureAvailable, graph?.photo.captureReadiness == .ready,
              let device = videoCaptureDevice else { return false }
        let stamp = focalRequestStamp()
        guard lensSourceStability.withLock({ $0.remainingGrace(stamp: stamp, at: ProcessInfo.processInfo.systemUptime) == 0 }) else { return false }
        return lensCaptureGate.isReady(zoom: device.videoZoomFactor,
            isRamping: device.isRampingVideoZoom)
    }

    /// 镜头取景是否到位：zoom ramp 已停 && zoom 命中目标。**只看 zoom（取景），不看 constituent**——
    /// 用哪颗物理镜头由系统在 zoom 变化时按条件决定（能切长焦就切、近物/暗光裁主摄），都是合法结果，
    /// capture 不该等某颗特定镜头（否则系统拒绝长焦时快门假死）。zoom ramp 总会停，所以这总会到位。
    private func lensIsOnTarget() -> Bool {
        guard let device = videoCaptureDevice else { return false }
        return lensCaptureGate.isOnTarget(zoom: device.videoZoomFactor, isRamping: device.isRampingVideoZoom)
    }

    /// 重新评估镜头是否稳定。由 constituent/zoom KVO 与 lensSettleTask 轮询「戳一下」触发——
    /// 它们不再各自翻转状态，只让这里基于设备真值重新判断（单一判定点）。到位即打点 since、
    /// 回退（又开始 ramp）即清空 since 让 grace 重新计时、到位且 grace 走完即 finishLensSwitch。
    private func evaluateLensSettle() {
        guard let device = videoCaptureDevice,
              lensCaptureGate.evaluate(zoom: device.videoZoomFactor, isRamping: device.isRampingVideoZoom,
                now: ProcessInfo.processInfo.systemUptime) else { return }
        finishLensSwitch(reason: "on_target", failed: false)
    }

    /// 标记一次镜头切换彻底结束（幂等）。on-target + grace 命中，或 maxWait 兜底超时调用。
    private func finishLensSwitch(reason: String, failed: Bool) {
        updateRAWCaptureState()
        guard let targetZoom = lensCaptureGate.targetZoom else { return }
        lensSwitchFailed = failed
        framingSettledAt = failed ? nil : ProcessInfo.processInfo.systemUptime
        if failed {
            lensCaptureGate.fail()
            cancelUnexposedCapture()
        }
        lensSettleTask?.cancel(); lensSettleTask = nil
        lensSettleDeadline = nil
        let active = videoCaptureDevice?.activePrimaryConstituent?.localizedName ?? "nil"
        Log.session.info("lens_settled reason=\(reason, privacy: .public) active=\(active, privacy: .public) zoom=\(String(format: "%.2f", targetZoom)) failed=\(failed)")
        diagnostics.event("focal_settled", "focal_seq=\(applyFocalToken) reason=\(reason) failed=\(failed) target_zoom=\(targetZoom) \(videoCaptureDevice.map(Self.deviceDiagnosticFields) ?? "device=none")")
        flowDiagnostics.flush(reason: "focal_settled", force: true)
        promoteReadinessIfPossible()
        // Evaluate the optional telephoto lock without requiring a particular source to capture.
        if !failed { scheduleTeleLockAfterSettle() }
    }

    /// 开始一次镜头切换：登记目标 zoom + 启动稳定轮询。capture 就绪只看 zoom 到位（见 lensIsOnTarget）。
    /// - zslGraceMs: zoom 到位后给系统 constituent crossfade 收尾的额外等待。
    /// - maxWaitMs: 兜底放弃时刻，超时终结本次请求并拒绝拍摄；重新选焦距后可重试。
    private func beginLensSwitch(zoom: CGFloat, zslGraceMs: Int, maxWaitMs: Int, hardwarePending: Bool = false) {
        framingSettledAt = nil
        let stamp = CameraLensCaptureGate.RequestStamp(generation: diagnosticGeneration, focalSequence: applyFocalToken)
        latestFocalRequest.withLock { $0 = stamp.focalSequence }
        lensCaptureGate.begin(zoom: zoom, graceMs: zslGraceMs, hardwarePending: hardwarePending, stamp: stamp)
        lensSwitchFailed = false
        // Record an already-applied position before yielding to another main-actor task.
        // Pending hardware still has to acknowledge its request before grace can begin.
        evaluateLensSettle()
        pollLensSettle(maxWaitMs: maxWaitMs)
    }

    private func pollLensSettle(maxWaitMs: Int, preservingDeadline: Bool = false) {
        guard let stamp = lensCaptureGate.requestStamp else { return }
        let newDeadline = ProcessInfo.processInfo.systemUptime + Double(maxWaitMs) / 1_000
        let deadline = preservingDeadline ? lensSettleDeadline ?? newDeadline : newDeadline
        lensSettleDeadline = deadline
        lensSettleTask?.cancel()
        lensSettleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, self.permitsFocalRequest(stamp.focalSequence, generation: stamp.generation),
                      self.lensCaptureGate.requestStamp == stamp else { return }
                self.evaluateLensSettle()
                if !self.lensCaptureGate.isTransitioning { return }
                if ProcessInfo.processInfo.systemUptime >= deadline {
                    self.finishLensSwitch(reason: "max_wait(\(maxWaitMs)ms)", failed: true)
                    return
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    /// Recheck readiness without restarting the budget already spent on storage/preview.
    private func waitForReadyToCapture(admission: CameraCaptureAdmission.Token) async -> Bool {
        guard !lensCaptureGate.hasFailed else { return false }
        let start = ProcessInfo.processInfo.systemUptime
        while !Task.isCancelled, isCaptureAdmissionValid(admission), !admission.deadline.hasExpired(),
              !lensCaptureGate.hasFailed, !isReadyToCapture {
            try? await Task.sleep(for: .milliseconds(15))
        }
        let waited = (ProcessInfo.processInfo.systemUptime - start) * 1000
        if isReadyToCapture {
            Log.capture.info("capture_ready_wait waited=\(String(format: "%.0f", waited))ms")
        } else {
            Log.capture.error("capture_ready_timeout waited=\(String(format: "%.0f", waited))ms on_target=\(self.lensIsOnTarget()) avail=\(self.isCaptureAvailable)")
        }
        return !Task.isCancelled && isCaptureAdmissionValid(admission)
            && !admission.deadline.hasExpired() && isReadyToCapture
    }

    /// 安全快门：限制 AE 最长曝光时间，严格走经典 1/focal（35mm 等效）防手持模糊。
    /// 35mm 等效焦距 = `FocalLengthOption.rawValue`，已折算 W/T 物理镜头 + 数码裁切。
    ///   24mm → 1/24s, 35mm → 1/35s, 50mm → 1/50s, 100mm → 1/100s, 200mm → 1/200s
    /// 不再叠加 OIS 放宽 / 主体运动地板——经验表明手持快照"宁可抬 ISO 出噪点、不可拉快门糊掉",
    /// 1/focal 是这条原则下的经典基线，OIS 在该基线之上只是锦上添花的额外余量。
    /// activeMaxExposureDuration 是无侵入做法：不破坏 .continuousAutoExposure，AE 在上限内自由调节；
    /// 触顶时自动改抬 ISO，符合"保锐优先"。
    /// 上下界用 format.min/maxExposureDuration 兜底，避免越界。
    nonisolated private func exposureDurationCap(focalMm: Int, format: AVCaptureDevice.Format) -> CMTime {
        CameraCapturePolicy.exposureDurationCap(focalMm: focalMm,
            minimum: format.minExposureDuration, maximum: format.maxExposureDuration)
    }

    /// 把 CMTime 曝光时长格式化为人类可读字符串（"1/Ns" / "X.XXXs"）。
    /// nil / invalid 返回 "n/a"。capture_dispatch 等多处日志复用。
    nonisolated private func formatExposureCMTime(_ time: CMTime?) -> String {
        guard let time, time.isValid, !time.isIndefinite else { return "n/a" }
        let s = CMTimeGetSeconds(time)
        guard s > 0, s.isFinite else { return "n/a" }
        if s < 1 { return "1/\(Int(round(1.0 / s)))s" }
        return String(format: "%.3fs", s)
    }

    /// 外部入口：切换等效焦距
    func setFocalLength(_ option: FocalLengthOption, animated: Bool = true) {
        diagnostics.event("focal_change_requested", "from_mm=\(currentFocalLength.rawValue) focal_mm=\(option.rawValue) animated=\(animated) exposing=\(isExposing) readiness=\(readiness.logValue)")
        guard !isExposing, focalInfo.options.contains(option) else {
            diagnostics.event("focal_rejected", "focal_mm=\(option.rawValue) reason=\(isExposing ? "exposing" : "unsupported")")
            return
        }
        if option == currentFocalLength, let device = videoCaptureDevice,
           lensCaptureGate.canReuseSelection(generation: diagnosticGeneration,
               zoom: device.videoZoomFactor, isRamping: device.isRampingVideoZoom) {
            diagnostics.event("focal_change_reused", "focal_seq=\(applyFocalToken) focal_mm=\(option.rawValue)")
            return
        }
        syncCurrentFocalLength(option)
        applyFocalLength(option, animated: animated)
    }

    /// 单点更新 currentFocalLength 并同步 Camera Control picker 的选中索引。
    /// 程序化设置 selectedIndex 不会回调 picker action，因此安全无重入。
    private func syncCurrentFocalLength(_ option: FocalLengthOption) {
        if currentFocalLength != option {
            currentFocalLength = option
        }
        systemControls?.selectFocalLength(option)
    }

    /// Ramp to the selected zoom under the restricted switching policy. Request tokens discard
    /// superseded hardware work; the capture gate waits for acknowledgement, zoom and ZSL grace.
    /// Supported iOS 27 telephoto selections then lock their constituent with a separate grace.
    private func applyFocalLength(_ option: FocalLengthOption, animated: Bool = true) {
        guard let device = videoCaptureDevice else {
            Log.session.error("focal_apply_no_device option=\(option.rawValue)")
            return
        }
        guard let target = focalInfo.constituent(for: option) else {
            Log.session.error("focal_apply_no_constituent option=\(option.rawValue) info_constituents=\(self.focalInfo.constituents.count)")
            return
        }

        // 边界保护：targetZoom 恰在 target.virtualZoomRange.lowerBound 上时（24mm/100mm），
        // ramp 终点落在 switchover 阈值上，系统判定有歧义可能选错 constituent。
        // 加 0.05 ε 推进区间内部（FOV 偏差：100mm→100.6mm，24mm→24.6mm，肉眼不可察）。
        // UW 的 lowerBound = 1.0 是设备最小 zoom，没有低位 constituent 可漂移，跳过该补偿。
        let baseZoom = focalInfo.virtualZoomFactor(for: option)
        let needsBoundaryBias = target.virtualZoomRange.lowerBound > 1.0 &&
                                abs(baseZoom - target.virtualZoomRange.lowerBound) < 0.01
        let targetZoom = needsBoundaryBias ? baseZoom + 0.05 : baseZoom

        applyFocalToken &+= 1
        let focalSequence = applyFocalToken
        let focalGeneration = diagnosticGeneration
        latestFocalRequest.withLock { $0 = focalSequence }
        flowDiagnostics.beginFocal(focalSequence)

        // Ramp rate is computed on the hardware queue from the actual zoom, not the optimistic UI target.

        // 单一路径：只把 videoZoomFactor 平滑 ramp 到目标。系统在 ramp 跨越 switchover 阈值时自己做
        // 硬件 crossfade 切 constituent（能切长焦就切、近物/暗光裁主摄）；固定 zoom 下 .restricted 禁止
        // 场景驱动 fallback（见 applyConstituentSwitchingPolicy）。长焦焦段在 settle 后按设备锁定
        //（scheduleTeleLockAfterSettle——iOS 27 per-device lock，仅在 zoom 已入长焦区间后锁定，无旧式
        // 全局 .locked 的钳制瞬跳）；离开长焦焦段的 ramp 由策略重申解锁。不再 deep-ramp
        // 过冲 → 无前后抖动；不再等特定 constituent → 系统拒长焦不假死（锁定仅锦上添花）。
        let maxZoom = device.activeFormat.videoMaxZoomFactor
        let finalZoom = max(1.0, min(maxZoom, targetZoom))
        // The hardware queue records the full snapshot when it applies this request.
        diagnostics.event("focal_begin", "focal_seq=\(focalSequence) generation=\(focalGeneration) focal_mm=\(option.rawValue) target_zoom=\(finalZoom) animated=\(animated)")

        // 乐观更新 UI 焦距 + 立即登记镜头切换目标。此刻设备 zoom 仍是旧值，lensIsOnTarget() 因
        // |旧 zoom − finalZoom| > 0.1 而为 false，isReadyToCapture 仍正确 gate（不会误判已就绪而
        // 让 ZSL 选到旧帧）——所以可以安全地先登记、再异步配置设备。
        self.currentZoomFactor = finalZoom
        // capture 就绪只等 zoom ramp 停（取景到位）+ 一点 ZSL grace 给系统的 constituent crossfade 收尾；
        // 不再等特定 constituent（系统说了算）——所以系统拒绝长焦时快门不假死。maxWait 仅异常兜底。
        // 跨 switchover 的切换实测会停帧 2s+（真机日志：35→13mm 全程 2.1-2.5s），maxWait 放宽到
        // 2.8s 让 settle 判定覆盖真实切换窗口，避免「max_wait 超时但设备仍在 ramp」的假 settle。
        let hardwareNow = max(1, videoCaptureDevice.map { CGFloat($0.videoZoomFactor) } ?? currentZoomFactor)
        let crossesConstituent = focalInfo.crossesConstituentBoundary(fromZoom: hardwareNow, toZoom: finalZoom)
        beginLensSwitch(zoom: finalZoom, zslGraceMs: 150, maxWaitMs: crossesConstituent ? 2800 : 1200, hardwarePending: true)
        // 同 constituent 内的短跳用**高速短 ramp**：立即设置（上一版）消除了 ramp 死启动的
        // 迟滞感，但真机观感反馈「跳变生硬」——离散跳切对连续取景的视觉冲击大于 ~200-300ms
        // 的连续运动（同镜头跳变 ≤1 档光变，高速率 32 下实际时长与此相当）。跨 switchover
        // 仍走速率阶梯 ramp——渐进逼近让系统从容做 constituent crossfade，避免立即越过阈值
        // 触发更重的管线重配。
        let usesRamp = animated
        let usesFastRamp = !crossesConstituent
        // 目标焦段的承载镜头是长焦 → settle 后锁定该物理镜头（scheduleTeleLockAfterSettle）
        let teleTarget = focalInfo.constituent(for: option)?.device === focalInfo.teleConstituent?.device
        let teleDevice = focalInfo.teleConstituent?.device

        // 设备 I/O（lockForConfiguration + ramp + 安全快门）移到 sessionQueue 执行。streaming 中
        // **首次** lockForConfiguration 会阻塞调用线程数百 ms（系统等采集管线到安全配置点）；放在
        // 主线程就会卡住预览/手势 → 用户感知的「第一次切焦距卡顿」。与 adjustFrameRateForPressure
        // 同款「设备配置走 sessionQueue」模式（Apple AVCam 惯例）。.auto + ramp 单一路径逻辑不变。
        let focalQueuedAt = ProcessInfo.processInfo.systemUptime
        sessionQueue.async { [weak self] in
            self?.diagnostics.event("focal_dequeued", "focal_seq=\(focalSequence) wait_ms=\(Diagnostics.milliseconds(since: focalQueuedAt))")
            self?.configureFocalOnSessionQueue(
                device: device, finalZoom: finalZoom,
                animated: usesRamp, fastRamp: usesFastRamp, teleTarget: teleTarget,
                teleDevice: teleDevice,
                focalMm: option.rawValue, focalSequence: focalSequence, generation: focalGeneration
            )
        }
    }

    /// applyFocalLength 的设备配置段，在 sessionQueue 上执行（nonisolated，不触碰 @MainActor 状态）。
    /// 把 lockForConfiguration/ramp 从主线程移走，避免首次配置阻塞主线程导致预览掉帧。
    nonisolated private func configureFocalOnSessionQueue(
        device: AVCaptureDevice, finalZoom: CGFloat, animated: Bool, fastRamp: Bool, teleTarget: Bool,
        teleDevice: AVCaptureDevice?, focalMm: Int, focalSequence: UInt64, generation: UInt64
    ) {
        let configuring = diagnostics.span("focal_hardware_apply", "focal_seq=\(focalSequence) focal_mm=\(focalMm)")
        var configurationStatus = "error"
        defer {
            configuring.end(configurationStatus, "focal_seq=\(focalSequence)")
            let succeeded = configurationStatus == "ok"
            Task { @MainActor [weak self] in
                guard let self, self.permitsFocalRequest(focalSequence, generation: generation) else { return }
                if succeeded {
                    self.lensCaptureGate.hardwareApplied()
                    self.evaluateLensSettle()
                } else {
                    self.finishLensSwitch(reason: "hardware_apply_failed", failed: true)
                }
            }
        }
        guard permitsFocalRequest(focalSequence, generation: generation) else {
            configurationStatus = "superseded"
            return
        }
        do {
            let lockStart = ProcessInfo.processInfo.systemUptime
            try device.lockForConfiguration()
            let lockWaitMS = (ProcessInfo.processInfo.systemUptime - lockStart) * 1_000
            // lockForConfiguration may wait while the user selects another focal length or leaves.
            guard permitsFocalRequest(focalSequence, generation: generation) else {
                device.unlockForConfiguration()
                configurationStatus = "superseded"
                return
            }
            // Keep a lock only when it holds the intended telephoto source. Other locks
            // are explicitly released before restoring the zoom-driven restricted policy.
            let policyState: String
            let policySpan = diagnostics.span("focal_policy_apply", "focal_seq=\(focalSequence)")
            if teleTarget && device.primaryConstituentDeviceSwitchingBehavior == .locked,
               device.activePrimaryConstituent === teleDevice {
                policyState = "kept_tele_lock"
            } else {
                policyState = Self.applyConstituentSwitchingPolicy(to: device)
            }
            policySpan.end("ok", "policy=\(policyState)")
            guard let transition = CameraZoomTransition(currentZoom: device.videoZoomFactor, targetZoom: finalZoom,
                isRamping: device.isRampingVideoZoom, animated: animated, fastRamp: fastRamp) else {
                device.unlockForConfiguration()
                configurationStatus = "invalid_zoom"
                return
            }
            let zoomSpan = diagnostics.span("focal_zoom_apply", "focal_seq=\(focalSequence)")
            if let anchor = transition.anchorZoom { device.videoZoomFactor = anchor }
            if transition.usesRamp {
                device.ramp(toVideoZoomFactor: transition.targetZoom, withRate: transition.rate)
            } else {
                device.videoZoomFactor = transition.targetZoom
            }
            zoomSpan.end()
            let exposureSpan = diagnostics.span("focal_exposure_limit", "focal_seq=\(focalSequence)")
            let safeShutter = exposureDurationCap(focalMm: focalMm, format: device.activeFormat)
            device.activeMaxExposureDuration = safeShutter
            exposureSpan.end()
            device.unlockForConfiguration()
            diagnostics.event("focal_transition_plan", "focal_seq=\(focalSequence) anchor_zoom=\(transition.anchorZoom.map { String(format: "%.3f", Double($0)) } ?? "none") target_zoom=\(transition.targetZoom) rate=\(transition.rate) ramp=\(transition.usesRamp) policy=\(policyState)")
            diagnostics.event("focal_device_locked", "focal_seq=\(focalSequence) wait_ms=\(String(format: "%.2f", lockWaitMS))")
            diagnostics.event("focal_ramp_issued", "focal_seq=\(focalSequence) \(Self.deviceDiagnosticFields(device))")
            configurationStatus = "ok"
            let active = device.activePrimaryConstituent?.localizedName ?? "nil"
            Log.session.info("focal_applied option=\(focalMm)mm target_zoom=\(String(format: "%.2f", finalZoom))x active=\(active, privacy: .public) animated=\(animated)")
        } catch {
            Log.session.error("focal_apply_lock_failed error=\(error.localizedDescription, privacy: .public)")
        }
    }

    nonisolated private func permitsFocalRequest(_ sequence: UInt64, generation: UInt64) -> Bool {
        latestFocalRequest.withLock { $0 == sequence } && sessionIntent.withLock { $0.permitsStart(generation) }
    }

    nonisolated private func focalRequestStamp() -> CameraLensCaptureGate.RequestStamp {
        CameraLensCaptureGate.RequestStamp(generation: diagnosticGeneration,
            focalSequence: latestFocalRequest.withLock { $0 })
    }

    // MARK: - 9. 拍照

    func capturePhoto(
        admission suppliedAdmission: CameraCaptureAdmission.Token? = nil,
        live: Bool = false,
        raw: Bool = false,
        expectedRAWFormat: CameraRAWFormat? = nil,
        hdr: Bool = false,
        previewFrame: CameraPreviewFrame? = nil,
        trace: DiagnosticTrace? = nil,
        onWillCapture: ((TimeInterval) -> Void)? = nil,
        onExposureComplete: ((TimeInterval) -> Void)? = nil,
        onShutterReady: @escaping () -> Void = {},
        onStillCaptured: (@MainActor (CaptureStill) async -> Void)? = nil,
        onFinalStill: ((Data) -> Void)? = nil,
        completion: @escaping (Result<CaptureResult, CameraCaptureFailure>) -> Void
    ) {
        let captureTrace = trace ?? DiagnosticTrace()
        let rawFormat = raw ? graph.flatMap {
            CameraRAWCapturePolicy.format(output: $0.photo, zoom: videoCaptureDevice?.videoZoomFactor ?? 0)
        } : nil
        guard (!hdr || (PhotoCaptureMode.supportsHDR && rawFormat?.kind == .appleProRAW)),
              !raw || (rawFormat != nil && !live && (expectedRAWFormat == nil || expectedRAWFormat == rawFormat)) else {
            if let suppliedAdmission { cancelCaptureAdmission(suppliedAdmission) }
            updateRAWCaptureState()
            captureTrace.event("raw_capture_unavailable")
            onShutterReady()
            completion(.failure(hdr ? .hdrUnavailable : .unavailable))
            return
        }
        // A requested Live Photo must not silently turn into a still when capability is lost.
        guard !live || livePhotoBuffer.isReady else {
            if let suppliedAdmission { cancelCaptureAdmission(suppliedAdmission) }
            updateLivePhotoCaptureState(reason: "capture_guard")
            captureTrace.event("live_photo_request_unavailable", "buffer_ready=\(livePhotoBuffer.isReady)")
            onShutterReady()
            completion(.failure(.livePhotoUnavailable))
            return
        }
        guard let admission = suppliedAdmission ?? beginCaptureAdmission(),
              isCaptureAdmissionValid(admission) else {
            if let suppliedAdmission { cancelCaptureAdmission(suppliedAdmission) }
            onShutterReady()
            completion(.failure(.interrupted))
            return
        }
        if let previewFrame {
            guard previewFrame.generation == admission.sessionGeneration,
                  previewFrame.focalSequence == admission.focalSequence,
                  previewFrame.sourceRevision == lensSourceStability.withLock({ $0.revision }) else {
                cancelCaptureAdmission(admission)
                captureTrace.event("capture_skip", "reason=preview_source_changed")
                onShutterReady()
                completion(.failure(.previewUnavailable))
                return
            }
        }
        guard captureAdmission.withLock({ $0.beginPreparation(admission, generation: admission.sessionGeneration) }) else {
            onShutterReady()
            completion(.failure(.interrupted))
            return
        }
        let wantsLive = live
        let request = CaptureRequest(
            admission: admission,
            trace: captureTrace,
            onData: completion,
            onShutterReady: onShutterReady,
            onStillCaptured: onStillCaptured,
            onFinalStill: onFinalStill,
            soundMode: shutterSoundMode,
            onWillCapture: onWillCapture,
            onExposureComplete: onExposureComplete,
            expectsLiveMovie: wantsLive,
            rawFormat: rawFormat,
            hdr: hdr,
            previewSourceRevision: previewFrame?.sourceRevision
        )

        // 唯一闸门：await 直到 isReadyToCapture（根本可用 + 镜头到位 + ZSL grace）再 issue 给 AVF。
        // 取代旧的 isLensTransitioning + waitForLensSettled + waitForConstituentMatch 三段分散判定——
        // 三者现在都收敛进 isReadyToCapture 这一处谓词。修的根因：ZSL ring 里上一颗 constituent /
        // 过冲 zoom 的旧帧被选作出片源 → 用户选 35mm / 100mm 拍出的照片元数据/视野是错的镜头/焦段。
        // The admission carries one deadline through every pre-submission wait.
        captureGeneration &+= 1
        let generation = captureGeneration
        capturePreparationTask = Task { @MainActor [weak self] in
            guard let self else { request.onShutterReady(); request.onData(.failure(.cancelled)); return }
            defer {
                if self.captureGeneration == generation {
                    self.capturePreparationTask = nil
                    self.updateCaptureControls()
                }
            }
            let waiting = request.trace.span("capture_ready_wait")
            let ready = await self.waitForReadyToCapture(admission: admission)
            waiting.end(ready ? "ok" : "not_ready")
            let failure = ready
                ? await self.waitForExposureApplication(admission: admission, trace: request.trace)
                : self.preparationFailure(admission)
            if let failure {
                self.cancelCaptureAdmission(admission)
                request.onShutterReady(); request.onData(.failure(failure)); return
            }
            await self.issueCapturePhoto(request)
        }
    }

    private func preparationFailure(_ admission: CameraCaptureAdmission.Token) -> CameraCaptureFailure {
        if lensSwitchFailed { return .lensUnavailable }
        if !isCaptureAdmissionValid(admission) { return .interrupted }
        if Task.isCancelled { return .cancelled }
        if admission.deadline.hasExpired() { return .preparationTimedOut }
        return .unavailable
    }

    /// capturePhoto 主体——拆出来是为了让外层 capturePhoto 能 await waitForReadyToCapture。
    /// 必须 @MainActor：访问 photoOutput / videoCaptureDevice / inFlightCaptures。
    private func issueCapturePhoto(_ request: CaptureRequest) async {
        var request = request
        guard !Task.isCancelled, isCaptureAdmissionValid(request.admission),
              !request.admission.deadline.hasExpired() else {
            let failure = preparationFailure(request.admission)
            cancelCaptureAdmission(request.admission)
            request.onShutterReady()
            request.onData(.failure(failure))
            return
        }
        guard !request.expectsLiveMovie || livePhotoBuffer.isReady else {
            updateLivePhotoCaptureState(reason: "capture_issue_guard")
            request.trace.event("live_photo_request_unavailable", "stage=issue buffer_ready=\(livePhotoBuffer.isReady)")
            cancelCaptureAdmission(request.admission)
            request.onShutterReady()
            request.onData(.failure(.livePhotoUnavailable))
            return
        }
        request.trace.event("capture_issue", "camera=\(diagnostics.id)")
        // 防御性兜底：waitForReadyToCapture 返回 ready 到这里之间仍隔着调度边界，其间 session 可能被
        // 切后台 / stopSession 拆掉 connection。无 active connection 时 photoOutput.capturePhoto 会抛
        // NSException 崩溃——这里改为优雅终结：放开快门并报告不可用，释放后处理槽位。
        guard let photoOutput = graph?.photo, photoOutput.connection(with: .video)?.isActive == true else {
            Log.capture.error("capture_skip reason=no_active_connection")
            cancelCaptureAdmission(request.admission)
            request.onShutterReady()
            request.onData(.failure(.unavailable))
            return
        }
        // Prefer HEIF when supported, with JPEG as the system fallback.
        let settings: AVCapturePhotoSettings
        if let rawFormat = request.rawFormat {
            guard rawFormat == CameraRAWCapturePolicy.format(output: photoOutput, zoom: videoCaptureDevice?.videoZoomFactor ?? 0) else {
                updateRAWCaptureState()
                cancelCaptureAdmission(request.admission)
                request.onShutterReady(); request.onData(.failure(request.hdr ? .hdrUnavailable : .unavailable))
                return
            }
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat.pixelFormat, processedFormat: nil)
        } else if photoOutput.availablePhotoCodecTypes.contains(.hevc) {
            settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        } else {
            settings = AVCapturePhotoSettings()
        }
        // RAW stills cannot use the processed 24 MP fusion size.
        let maximum = photoOutput.maxPhotoDimensions
        if request.hdr {
            guard !photoOutput.isAutoDeferredPhotoDeliveryEnabled, let device = videoCaptureDevice,
                  let dimensions = CameraCapturePolicy.hdrPhotoDimensions(
                    from: device.activeFormat.supportedMaxPhotoDimensions, outputMaximum: maximum) else {
                cancelCaptureAdmission(request.admission)
                request.onShutterReady(); request.onData(.failure(.hdrUnavailable))
                return
            }
            settings.maxPhotoDimensions = dimensions
        } else if request.rawFormat != nil, CameraCapturePolicy.requiresDeferredDelivery(maximum) {
            if let device = videoCaptureDevice,
               let directSize = CameraCapturePolicy.automaticPhotoDimensions(
                   from: device.activeFormat.supportedMaxPhotoDimensions, allowsDeferredDelivery: false) {
                settings.maxPhotoDimensions = directSize
            }
        } else {
            settings.maxPhotoDimensions = maximum
        }
        // Prioritize image quality, bounded by the output capability.
        settings.photoQualityPrioritization = CameraCapturePolicy.qualityPrioritization(supportedMax: photoOutput.maxPhotoQualityPrioritization)
        if request.rawFormat?.kind == .bayerRAW { settings.photoQualityPrioritization = .speed }

        settings.embedsDepthDataInPhoto = false
        settings.embedsPortraitEffectsMatteInPhoto = false
        settings.embedsSemanticSegmentationMattesInPhoto = false

        // Live Photo：本次拍照要求动态视频时，给 settings 挂一个唯一临时 .mov 路径。
        // **不要**自己写 content identifier——AVCapture 会自动生成并写进静态图与视频原始字节，
        // 通过 livePhotoMovieMetadata 指定它会直接抛 NSInvalidArgumentException 崩溃。配对 id 由后处理
        // 阶段从原始视频读出后，统一写进重编码的视频与静态图（见 LivePhotoProcessor / CameraView）。
        // 视频在 didFinishProcessingLivePhotoToMovieFileAt 回调里到达（约 shutter 后 ~1.5s，因为 Live
        // 视频是 shutter 前后各 ~1.5s 的环形缓冲）。
        let wantsLive = request.expectsLiveMovie
        if wantsLive {
            let movieURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("livephoto_src_\(UUID().uuidString).mov")
            request.pendingMovieURL = movieURL
            request.includesLiveAudio = includesLiveAudio
        }

        // 抓取当前 rotation 角度（避免在 sessionQueue 跨 actor 访问）。
        // 出片随物理朝向：横握出横片、竖握出竖片，与 iPhone 系统相机一致。
        // 见 applyVideoOrientationToOutputs 的"预览/出片解耦"说明。
        let rotationAngle = request.admission.rotationAngle.map { CGFloat($0) }
        let output = photoOutput
        let delegate = self

        // 登记进 inFlightCaptures：以 settings.uniqueID 为键，delegate 回调按 resolvedSettings.uniqueID
        // 找回本 request。必须在 dispatch capturePhoto **之前**登记，否则 willCapture/didFinishProcessing
        // 可能先于登记到达而丢失。
        inFlightCaptures[settings.uniqueID] = request
        let nativeTraceID = settings.uniqueID
        let delegateContext = CaptureDelegateContext(trace: request.trace)
        captureDelegateContexts.withLock { $0[nativeTraceID] = delegateContext }
        if wantsLive {
            let pairID = request.admission.id
            livePairIdentifiers.withLock { $0[nativeTraceID] = pairID }
        }
        request.trace.event("capture_registered", "av_id=\(settings.uniqueID) live=\(wantsLive)")
        request.trace.event("capture_input_format", "format=\(request.rawFormat?.kind.rawValue ?? "processed")")
        request.trace.event("capture_configuration", "camera=\(diagnostics.id) focal_seq=\(request.admission.focalSequence) focal_mm=\(request.admission.focalLength) flash=\(request.admission.flashEnabled ? "on" : "off") live=\(wantsLive) prioritization=\(settings.photoQualityPrioritization.rawValue) max_prioritization=\(photoOutput.maxPhotoQualityPrioritization.rawValue) photo=\(settings.maxPhotoDimensions.width)x\(settings.maxPhotoDimensions.height)")
        let watchedID = settings.uniqueID
        captureWatchdogs[watchedID] = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(request.rawFormat == nil ? 15 : 30)) } catch { return }
            Log.capture.error("capture_delivery_timeout id=\(watchedID)")
            self?.deliverCaptureIfReady(id: watchedID, terminal: true, failure: .deliveryTimedOut)
        }
        if Task.isCancelled || !isCaptureAdmissionValid(request.admission) {
            deliverCaptureIfReady(id: watchedID, terminal: true, failure: preparationFailure(request.admission))
            return
        }

        // 调度到 sessionQueue：AVCapturePhotoOutput 操作不占用主线程，快门响应更快
        let reqDims = settings.maxPhotoDimensions
        // 安全快门可观测性：抓 device 的 activeMaxExposureDuration（我们设的 cap）和 exposureDuration
        // (AE 当前一帧的实际曝光时间)。两者对比能一眼看出 cap 是否在咬：
        //   live=cap → AE 顶到上限了（低光场景）
        //   live<cap → 光线足够，AE 自由调，cap 没起作用
        let snapshotDevice = videoCaptureDevice
        let snapshotFocalInfo = focalInfo
        let snapshotAdmission = request.admission
        let snapshotTrace = request.trace
        sessionQueue.async { [self] in
            // Verbose hardware reads and formatting must not hold up shutter feedback on MainActor.
            snapshotTrace.event("capture_device_snapshot", "main_thread=\(Thread.isMainThread) \(snapshotDevice.map(Self.deviceDiagnosticFields) ?? "device=none")")
            let capStr = formatExposureCMTime(snapshotDevice?.activeMaxExposureDuration)
            let liveStr = formatExposureCMTime(snapshotDevice?.exposureDuration)
            Log.capture.info("capture_dispatch flash=\(snapshotAdmission.flashEnabled ? "on" : "off", privacy: .public) rotation=\(rotationAngle.map { "\(Int($0))°" } ?? "nil", privacy: .public) max_dims=\(reqDims.width)x\(reqDims.height) safe_shutter=\(capStr, privacy: .public) live_exposure=\(liveStr, privacy: .public)")
            let activeLens = snapshotDevice?.activePrimaryConstituent
            let lensName = activeLens?.localizedName ?? "nil"
            let lensNativeMm = snapshotFocalInfo.constituents.first { $0.device === activeLens }?.nativeMm ?? 0
            let liveZoom = snapshotDevice?.videoZoomFactor ?? 0
            let equivSet = snapshotAdmission.focalLength
            let equivLive = snapshotFocalInfo.equivalentMm(forZoom: liveZoom, activeConstituent: activeLens)
            let digiCrop = lensNativeMm > 0 ? Float(equivSet) / lensNativeMm : 0
            Log.capture.info("capture_focal equiv_set=\(equivSet)mm equiv_live=\(String(format: "%.1f", equivLive))mm lens=\(lensName, privacy: .public)/\(String(format: "%.0f", lensNativeMm))mm zoom=\(String(format: "%.2f", liveZoom))x digi_crop=\(String(format: "%.2f", digiCrop))x")
        }
        let enqueuedAt = ProcessInfo.processInfo.systemUptime
        let invocation = NativeCaptureInvocation(output: output, settings: settings, soundMode: request.soundMode,
            admission: request.admission, trace: request.trace, rotationAngle: rotationAngle,
            expectsLiveMovie: wantsLive, rawFormat: request.rawFormat, hdr: request.hdr,
            previewSourceRevision: request.previewSourceRevision, enqueuedAt: enqueuedAt,
            fillLight: photoCaptureModeDesired == .quality ? graph?.fillLight : nil)
        sessionQueue.async { delegate.invokeCapturePhoto(invocation) }
    }

    /// Runs only on the hardware queue. Source KVO updates the native grace synchronously,
    /// so an already-prepared capture cannot outrun its main-actor source-change callback.
    nonisolated private func invokeCapturePhoto(_ invocation: NativeCaptureInvocation, fillStage: FillLightStage = .initial) {
        let admission = invocation.admission
        let id = invocation.settings.uniqueID
        func finish(_ failure: CameraCaptureFailure) {
            invocation.fillLight?.end(id: id)
            Task { @MainActor in self.deliverCaptureIfReady(id: id, terminal: true, failure: failure) }
        }
        guard !admission.deadline.hasExpired() else { finish(.preparationTimedOut); return }
        guard permitsFocalRequest(admission.focalSequence, generation: admission.sessionGeneration),
              captureAdmission.withLock({ $0.permits(admission, generation: admission.sessionGeneration) }) else {
            invocation.trace.event("capture_skip", "reason=admission_cancelled")
            finish(.interrupted)
            return
        }
        guard invocation.output.connection(with: .video)?.isActive == true else {
            invocation.trace.event("capture_skip", "reason=connection_inactive_at_invoke")
            finish(.unavailable)
            return
        }
        if let rawFormat = invocation.rawFormat {
            let device = invocation.output.connection(with: .video)?.inputPorts.first?.input as? AVCaptureDeviceInput
            guard rawFormat == CameraRAWCapturePolicy.format(output: invocation.output, zoom: device?.device.videoZoomFactor ?? 0) else {
                invocation.trace.event("capture_skip", "reason=raw_capability_changed")
                finish(invocation.hdr ? .hdrUnavailable : .unavailable)
                return
            }
            if invocation.hdr {
                let dimensions = invocation.settings.maxPhotoDimensions
                let maximum = invocation.output.maxPhotoDimensions
                guard !invocation.output.isAutoDeferredPhotoDeliveryEnabled,
                      dimensions.width <= maximum.width, dimensions.height <= maximum.height,
                      device?.device.activeFormat.supportedMaxPhotoDimensions.contains(where: {
                          $0.width == dimensions.width && $0.height == dimensions.height
                      }) == true else { finish(.hdrUnavailable); return }
            }
        }
        guard !invocation.expectsLiveMovie || livePhotoBuffer.isReady else {
            invocation.trace.event("live_photo_request_unavailable", "stage=invoke")
            Task { @MainActor in
                self.updateLivePhotoCaptureState(reason: "capture_invoke_guard")
                self.deliverCaptureIfReady(id: id, terminal: true, failure: .livePhotoUnavailable)
            }
            return
        }
        let stamp = CameraLensCaptureGate.RequestStamp(generation: admission.sessionGeneration,
            focalSequence: admission.focalSequence)
        let now = ProcessInfo.processInfo.systemUptime
        if let revision = invocation.previewSourceRevision,
           lensSourceStability.withLock({ $0.revision != revision }) {
            invocation.trace.event("capture_skip", "reason=preview_source_changed")
            finish(.previewUnavailable)
            return
        }
        let sourceWait = lensSourceStability.withLock { $0.remainingGrace(stamp: stamp, at: now) }
        if sourceWait > 0 || invocation.output.captureReadiness != .ready || !exposureApplication.withLock({ $0.isReady }) {
            guard !exposureApplication.withLock({ $0.hasFailed }) else {
                finish(.exposureFailed)
                return
            }
            let delay = min(max(0.015, sourceWait), admission.deadline.remaining(at: now))
            invocation.trace.event("capture_native_wait", "reason=source_or_output_readiness wait_ms=\(Int(delay * 1_000))")
            Self.hardwareQueue.asyncAfter(deadline: .now() + delay) { self.invokeCapturePhoto(invocation, fillStage: fillStage) }
            return
        }
        if let graph = captureGraph.withLock({ $0 }), graph.photo === invocation.output,
           let fillLight = graph.fillLight, !fillLight.isReadyForCapture(id: id) {
            // Wait for the previous exposure's lamp to turn off before taking another photo.
            Self.hardwareQueue.asyncAfter(deadline: .now() + .milliseconds(50)) {
                self.invokeCapturePhoto(invocation, fillStage: fillStage)
            }
            return
        }
        if let angle = invocation.rotationAngle,
           let connection = invocation.output.connection(with: .video),
           connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if let fillLight = invocation.fillLight {
            switch fillStage {
            case .initial:
                if CameraFillLightPolicy.permits(flashEnabled: admission.flashEnabled,
                       standardStill: !invocation.expectsLiveMovie && invocation.rawFormat == nil && !invocation.hdr,
                       deferred: invocation.output.isAutoDeferredPhotoDeliveryEnabled,
                       zeroShutterLag: invocation.output.isZeroShutterLagEnabled),
                   invocation.output.supportedFlashModes.contains(.off),
                   admission.deadline.remaining(at: now) > CameraFillLightPolicy.initialSettle + CameraFillLightPolicy.reductionSettle,
                   fillLight.begin(id: id, point: fillLight.configuration.device.focusPointOfInterest, trace: invocation.trace) {
                    Self.hardwareQueue.asyncAfter(deadline: .now() + CameraFillLightPolicy.initialSettle) {
                        self.invokeCapturePhoto(invocation, fillStage: .metering)
                    }
                    return
                }
            case .metering:
                if fillLight.isLit(id: id), admission.deadline.remaining(at: now) > CameraFillLightPolicy.reductionSettle,
                   let (frame, _, receivedAt, focalSequence, _) = previewFrames.latestFrame(),
                   focalSequence == admission.focalSequence,
                   fillLight.reduceHighlights(id: id, frame: frame, receivedAt: receivedAt) {
                    Self.hardwareQueue.asyncAfter(deadline: .now() + CameraFillLightPolicy.reductionSettle) {
                        self.invokeCapturePhoto(invocation, fillStage: .reduced)
                    }
                    return
                }
            case .reduced:
                break
            }
        }
        // Lock ordering is lifecycle -> source -> admission. A pause or source change before
        // this commit keeps the request unissued and eligible for cancellation/retry.
        let committed = sessionIntent.withLock { intent in
            intent.permitsStart(admission.sessionGeneration) && lensSourceStability.withLock { source in
                source.remainingGrace(stamp: stamp, at: ProcessInfo.processInfo.systemUptime) == 0 &&
                    (invocation.previewSourceRevision == nil || invocation.previewSourceRevision == source.revision) &&
                    captureAdmission.withLock { $0.markIssued(admission, generation: admission.sessionGeneration) }
            }
        }
        guard committed else {
            if !admission.deadline.hasExpired(),
               permitsFocalRequest(admission.focalSequence, generation: admission.sessionGeneration),
               captureAdmission.withLock({ $0.permits(admission, generation: admission.sessionGeneration) }) {
                Self.hardwareQueue.asyncAfter(deadline: .now() + 0.015) { self.invokeCapturePhoto(invocation, fillStage: fillStage) }
            } else { finish(admission.deadline.hasExpired() ? .preparationTimedOut : .interrupted) }
            return
        }
        // Resolve against the current output configuration on the hardware queue.
        // AVFoundation owns flash metering and handles temporary unavailability.
        let requestedFlash: FlashMode = admission.flashEnabled ? .on : .off
        let usesFillLight = invocation.fillLight?.isLit(id: id) == true
        let nativeFlash: AVCaptureDevice.FlashMode = usesFillLight
            ? .off : requestedFlash.captureMode(supportedModes: invocation.output.supportedFlashModes)
        invocation.settings.flashMode = nativeFlash
        invocation.trace.event("capture_invoke", "av_id=\(id) hardware_wait_ms=\(Diagnostics.milliseconds(since: invocation.enqueuedAt)) flash_requested=\(requestedFlash.rawValue) flash_mode=\(nativeFlash == .on ? "on" : "off") lidar_fill=\(usesFillLight)")
        invocation.trace.event("capture_native_features",
            "zsl=\(invocation.output.isZeroShutterLagEnabled) responsive=\(invocation.output.isResponsiveCaptureEnabled) fast=\(invocation.output.isFastCapturePrioritizationEnabled) deferred=\(invocation.output.isAutoDeferredPhotoDeliveryEnabled)")
        if #available(iOS 18.0, *) {
            let supported = invocation.output.isShutterSoundSuppressionSupported
            let suppressNative = shutterAudio.canSuppressNativeSound(for: invocation.soundMode, supported: supported)
            invocation.trace.event("shutter_sound_route", "mode=\(invocation.soundMode.rawValue) supported=\(supported) native_suppressed=\(suppressNative)")
            if suppressNative {
                invocation.settings.isShutterSoundSuppressionEnabled = true
                if invocation.soundMode != .off {
                    captureDelegateContexts.withLock { $0[id]?.audio = (invocation.soundMode, admission.sessionGeneration) }
                }
            }
        }
        invocation.output.capturePhoto(with: invocation.settings, delegate: self)
    }

    // MARK: - 10. 后台 / 前台 / 停止

    /// 进入后台时调用：停止 capture session 释放摄像头硬件，但**保留** observers / KVO /
    /// rotationCoordinator / videoInput 的配置——回前台时 resumeSessionIfPossible 只需 startRunning,
    /// 不需要重新走整套 configureAndStartSession（节省 ~150ms 启动延迟 + 避免触发权限/format 重选）。
    /// 同时清空 stale pixel buffer，避免回前台瞬间 MTKView 显示老画面。
    func pauseSessionForBackground() {
        captureFeedbackGeneration &+= 1
        flowDiagnostics.flush(reason: "camera_pause", force: true)
        diagnostics.event("camera_pause_requested")
        finishLivePhotoRecording()
        sessionIntent.withLock { _ = $0.request(running: false) }
        cancelEntryPreparation()
        cancelUnexposedCapture()
        startupTask?.cancel()
        lensSettleTask?.cancel()
        lensSettleTask = nil
        lensSettleDeadline = nil
        stopLocationServices()
        beginCameraPreparation()
        let captureSession = session
        let fillLight = graph?.fillLight
        let shutterAudio = self.shutterAudio
        let pause = diagnostics.span("session_pause")
        sessionQueue.async {
            defer { pause.end() }
            let timer = Log.perf("session_pause", logger: Log.session)
            // An interrupted session retains its implicit start request until explicitly stopped.
            fillLight?.reset()
            captureSession?.stopRunning()
            shutterAudio.stop()
            timer.end()
        }
    }

    func resumeSessionIfPossible() {
        guard isCameraVisible, entryCoordinator.entrySceneIsActive,
              UIApplication.shared.applicationState != .background else { return }
        if !sessionIntent.withLock({ $0.needsForegroundResume }) {
            // A transient inactive scene may have missed interruptionEnded.
            // Sample the retained graph after any queued start/stop finishes.
            if sessionInterrupted, let graph {
                let generation = diagnosticGeneration
                sessionQueue.async { [weak self] in
                    guard !graph.session.isInterrupted else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionIntent.withLock({
                            $0.generation == generation && $0.endInterruption()
                        }) else { return }
                        self.resumeSessionIfPossible()
                    }
                }
            }
            return
        }
        diagnostics.event("camera_resume_requested")
        guard sessionConfigured, let graph else { requestCameraPermission(); return }
        let token = sessionIntent.withLock { $0.request(running: true) }
        beginEntryPreparation(generation: token)
        startupTask = Task { await resumeConfiguredSession(graph, generation: token) }
    }

    private func resumeConfiguredSession(_ graph: CaptureGraph, generation token: UInt64) async {
        guard sessionIntent.withLock({ $0.permitsStart(token) }) else { return }
        let pendingFocal = lensCaptureGate.isTransitioning ? currentFocalLength : nil
        lensSettleTask?.cancel()
        lensSettleTask = nil
        let intent = sessionIntent
        beginCameraPreparation()
        let captureSession = graph.session
        let output = graph.photo
        await refreshLivePhotoAudioForSession(generation: token)
        guard !Task.isCancelled, intent.withLock({ $0.permitsStart(token) }) else { return }
        let needsMicrophone = livePhotoAudio == .microphone && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let shutterAudio = self.shutterAudio
        let resume = diagnostics.span("session_resume")
        sessionQueue.async { [weak self] in
            defer { resume.end() }
            guard intent.withLock({ $0.permitsStart(token) }) else { return }
            let timer = Log.perf("session_resume", logger: Log.session)
            // A paused graph retains its inputs. Remove a stale microphone before
            // startRunning can renegotiate the route of music started in the background.
            if !needsMicrophone, let microphone = Self.audioInput(in: captureSession) {
                captureSession.beginConfiguration()
                captureSession.removeInput(microphone)
                captureSession.commitConfiguration()
            }
            shutterAudio.configure(recording: Self.audioInput(in: captureSession) != nil, output: output)
            if !captureSession.isRunning { captureSession.startRunning() }
            let running = captureSession.isRunning
            timer.end()
            let completedAt = ProcessInfo.processInfo.systemUptime
            let manager = self
            Task { @MainActor in
                guard let self = manager, self.sessionConfigured,
                      intent.withLock({ $0.permitsStart(token) }) else { return }
                self.entryDeviceConfigurationFinished(generation: token,
                    completedAt: completedAt, status: running ? "resumed" : "resume_failed")
                guard running else { self.setReadiness(.failed); return }
                self.reconcilePhotoDelivery()
                self.setReadiness(.waitingForFirstFrame)
                self.applyVideoOrientationToOutputs()
                let bias = self.exposureBias
                if let device = self.videoCaptureDevice,
                   self.exposureApplication.withLock({ $0.reapplyAfterResume(bias) }) {
                    self.scheduleExposureApplication(device: device)
                }
                if let pendingFocal {
                    // A hardware callback from the previous generation is deliberately ignored.
                    // Reissue the pending selection instead of leaving its acknowledgement gate closed.
                    self.applyFocalLength(pendingFocal, animated: false)
                } else if !self.lensCaptureGate.hasFailed, let device = self.videoCaptureDevice {
                    self.beginLensSwitch(zoom: self.lensCaptureGate.targetZoom ?? device.videoZoomFactor,
                        zslGraceMs: 150, maxWaitMs: 1200)
                }
                self.promoteReadinessIfPossible()
                self.updateLivePhotoBuffer()
                self.reconcileAudioInput()
                self.prepareForFirstCapture()
                self.startLocationServices()
            }
        }
    }

    /// 停止 session 并释放相机资源（导航离开时调用，防止多 session 竞争）
    func stopSession() {
        captureFeedbackGeneration &+= 1
        flowDiagnostics.flush(reason: "camera_close", force: true)
        diagnostics.event("camera_close_requested")
        // Invalidate callbacks before publishing entry changes, which also update controls.
        // Native delegate removal is serialized with session teardown below.
        systemControls?.invalidate()
        systemControls = nil
        isCameraVisible = false
        finishLivePhotoRecording()
        sessionIntent.withLock { _ = $0.request(running: false) }
        cancelEntryPreparation()
        cancelUnexposedCapture()
        // 取消可能仍在 await configureAndStartSession 的启动任务,
        // 避免它在 sessionQueue 上把 startRunning 跑完后我们又得排队 stopRunning。
        startupTask?.cancel()
        startupTask = nil
        captureGeneration &+= 1
        capturePreparationTask?.cancel()
        capturePreparationTask = nil

        diagnostics.measure("main_location_stop") { stopLocationServices() }
        focusHoldTimer?.invalidate()
        focusHoldTimer = nil
        isAdjustingAtFocusPoint = false
        exposureApplication.withLock { $0.reset() }
        // 及早失效所有 KVO，避免 session 停止期间仍有回调被派发到已释放的闭包
        let observersRelease = diagnostics.span("main_camera_observers_release")
        lensSourceStability.withLock { _ = $0.invalidateObservations() }
        focusObservation?.invalidate()
        focusObservation = nil
        zoomObservation?.invalidate()
        zoomObservation = nil
        pressureObservation?.invalidate()
        pressureObservation = nil
        captureRotationObservation?.invalidate()
        captureRotationObservation = nil
        constituentObservation?.invalidate()
        constituentObservation = nil
        whiteBalanceReadingObservation?.invalidate()
        whiteBalanceReadingObservation = nil
        currentVideoInput = nil
        rotationCoordinator = nil
        observersRelease.end()
        // 麦克风输入随 session 一并释放（最后的 sessionQueue 块停用音频会话）；下次入页由
        // reconcileAudioInput 按当时开关重新挂。
        livePhotoAudio = .disabled
        liveMicrophoneAttached = false
        // 清空 buffer（避免 stopRunning 后 MTKView 还显示上次的 frame）
        previewFrames.clearFrames()
        // 取消 NotificationCenter observer（deinit 因 Swift 6 隔离规则无法访问这些属性）
        if let subjectObserver = subjectAreaObserver {
            NotificationCenter.default.removeObserver(subjectObserver)
            subjectAreaObserver = nil
        }
        if let observer = sessionInterruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            sessionInterruptionObserver = nil
        }
        if let observer = sessionInterruptionEndedObserver {
            NotificationCenter.default.removeObserver(observer)
            sessionInterruptionEndedObserver = nil
        }
        if let observer = sessionRuntimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            sessionRuntimeErrorObserver = nil
        }
        lensSettleTask?.cancel()
        lensSettleTask = nil
        lensSettleDeadline = nil
        lensCaptureGate.reset()
        lensSwitchFailed = false
        applyFocalToken &+= 1
        sessionConfigured = false
        usesDeferredPhotoDelivery = false
        photoDeliveryConfigurationPending = false
        photoDeliveryReconciliationPending = false
        hasReceivedPreviewFrame = false
        previewFrames.resetFirstFrame()
        setReadiness(.idle)
        motionMonitor.stop()

        // setSampleBufferDelegate(nil) 与 stopRunning() 都是阻塞调用——主线程同步执行
        // 会让左滑返回动画卡顿。整体下放到 sessionQueue。
        let shutterAudio = self.shutterAudio
        guard let graph = takeCaptureGraph() else {
            sessionQueue.async { shutterAudio.stop() }
            return
        }
        let trace = diagnostics
        let stopQueuedAt = ProcessInfo.processInfo.systemUptime
        sessionQueue.async {
            trace.event("session_stop_dequeued", "wait_ms=\(Diagnostics.milliseconds(since: stopQueuedAt))")
            Self.releaseSession(graph, shutterAudio: shutterAudio, trace: trace)
        }
    }

    nonisolated private static func releaseSession(_ graph: CaptureGraph, shutterAudio: CameraShutterAudio, trace: DiagnosticTrace) {
        let session = graph.session
        let stopping = trace.span("session_stop_release")
        let timer = Log.perf("session_stop_release", logger: Log.session)
        trace.measure("session_detach_delegate") {
            graph.video.setSampleBufferDelegate(nil, queue: nil)
            graph.audio.setSampleBufferDelegate(nil, queue: nil)
            graph.fillLight?.detach()
        }
        if session.isRunning { trace.measure("session_stop_running") { session.stopRunning() } }
        if #available(iOS 18.0, *), session.controlsDelegateCallbackQueue != nil {
            trace.measure("session_controls_delegate_detach") { session.setControlsDelegate(nil, queue: nil) }
        }
        shutterAudio.stop()
        let release = trace.span("session_release_io")
        session.beginConfiguration()
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        if #available(iOS 18.0, *) {
            for control in session.controls { session.removeControl(control) }
        }
        session.commitConfiguration()
        release.end()
        timer.end()
        stopping.end()
    }

    // MARK: - 12. 位置服务

    func captureLocation(at date: Date) -> CLLocation? { locationProvider.location(at: date) }

    private func startLocationServices() {
        guard isCameraVisible, sessionConfigured, sessionIntent.withLock({ $0.wantsRunning }) else { return }
        locationProvider.start()
    }

    private func stopLocationServices() { locationProvider.stop() }

}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate（实时预览样本帧）
extension CameraManager: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let reason = CMGetAttachment(sampleBuffer, key: kCMSampleBufferAttachmentKey_DroppedFrameReason, attachmentModeOut: nil) as? String ?? "unknown"
        flowDiagnostics.captureDropped(reason: reason)
        let now = ProcessInfo.processInfo.systemUptime
        let report = previewFrames.recordDrop(reason: reason, at: now)
        if let count = report { diagnostics.event("preview_capture_drop", "count=\(count) reason=\(reason)") }
    }

    @preconcurrency nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard sessionIntent.withLock({ $0.wantsRunning }) else { return }
        if output is AVCaptureAudioDataOutput {
            livePhotoBuffer.appendAudio(sampleBuffer)
            return
        }
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        livePhotoBuffer.appendVideo(sampleBuffer)
        self.setLatestPixelBuffer(buffer)
        let framePTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        flowDiagnostics.capture(at: ProcessInfo.processInfo.systemUptime, pts: framePTS,
            width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        // 扩展裁切上限的换轨点：帧流断裂（跨镜头切换停帧后的第一帧）处对齐 KVO 登记
        // 的新上限，保证裁切恰在新镜头内容上生效。KVO/帧内容错位即预览闪跳的根因。
        if let latch = cropCeilingSync.withLock({ $0.frameArrived(pts: framePTS, at: ProcessInfo.processInfo.systemUptime) }) {
            let ceilingText = latch.ceiling.isFinite ? String(format: "%.2f", latch.ceiling) : "unbounded"
            let gapText = latch.gapSeconds.map { String(format: "%.0f", $0 * 1_000) } ?? "first_frame"
            diagnostics.event("preview_stream_ceiling_latched",
                "ceiling=\(ceilingText) gap_ms=\(gapText) age_ms=\(String(format: "%.0f", latch.ageSeconds * 1_000))")
        }
        self.logFirstFrameOnce(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        // 不再 dispatch main 触发 setNeedsDisplay：MTKView 已切换到 CADisplayLink 驱动
        // （MetalPreview.swift），每个 vsync 调一次 draw(in:)，draw 内部按 frameId 去重。
        // 这里只负责把最新帧写入 lock 保护的 buffer，主队列零负担。
    }
}

// MARK: - AVCapturePhotoCaptureDelegate
extension CameraManager: AVCapturePhotoCaptureDelegate {
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput,
        didFinishCapturingDeferredPhotoProxy deferredPhotoProxy: AVCaptureDeferredPhotoProxy?, error: (any Error)?) {
        guard let proxy = deferredPhotoProxy else { return } // didFinishCaptureFor terminates a failed request.
        let id = proxy.resolvedSettings.uniqueID
        let trace = captureDelegateContexts.withLock { $0[id]?.trace }
        guard error == nil, let data = proxy.fileDataRepresentation() else {
            trace?.event("deferred_photo_proxy_failed")
            return
        }
        let dimensions = proxy.resolvedSettings.photoDimensions
        let deferred = DeferredPhotoState(width: Int(dimensions.width), height: Int(dimensions.height))
        trace?.event("deferred_photo_proxy_received", "bytes=\(data.count) final=\(dimensions.width)x\(dimensions.height)")
        DispatchQueue.main.async {
            guard let request = self.inFlightCaptures[id], request.rawFormat == nil,
                  !request.expectsLiveMovie, !request.stillArrived else { return }
            self.mutateCapture(id) {
                $0.stillData = data
                $0.deferredPhoto = deferred
                $0.stillArrived = true
            }
            self.deliverCaptureIfReady(id: id, terminal: false)
        }
    }

    /// 从原生曝光回调触发叶片和快门音，让两者跟随实际拍摄时刻。
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        let startedAt = CACurrentMediaTime()
        let id = resolvedSettings.uniqueID
        let context = captureDelegateContexts.withLock { contexts in
            let context = contexts[id]
            contexts[id]?.audio = nil
            return context
        }
        Log.capture.info("delegate_will_capture")
        context?.trace.event("exposure_begin_native", "av_id=\(id) flash_enabled=\(resolvedSettings.isFlashEnabled)")
        if let context, let audio = context.audio {
            Self.hardwareQueue.async { [shutterAudio, sessionIntent] in
                guard sessionIntent.withLock({ $0.permitsStart(audio.generation) }) else { return }
                let delay = Diagnostics.milliseconds(since: startedAt)
                let playback = context.trace.span("shutter_audio_feedback", "mode=\(audio.mode.rawValue) callback_to_request_ms=\(delay)")
                let result = shutterAudio.play(audio.mode)
                playback.end(result?.rawValue ?? "unavailable")
            }
        }
        DispatchQueue.main.async { self.inFlightCaptures[id]?.onWillCapture?(startedAt) }
    }

    nonisolated private func endFillLight(for id: Int64, output: AVCapturePhotoOutput) {
        guard let graph = captureGraph.withLock({ $0 }), graph.photo === output, let fillLight = graph.fillLight else { return }
        Self.hardwareQueue.async { fillLight.end(id: id) }
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        let endedAt = CACurrentMediaTime()
        Log.capture.info("delegate_did_capture dims=\(resolvedSettings.photoDimensions.width)x\(resolvedSettings.photoDimensions.height)")
        let id = resolvedSettings.uniqueID
        endFillLight(for: id, output: output)
        captureDelegateContexts.withLock { $0[id]?.trace }?.event("exposure_end_native", "av_id=\(id) resolved_photo=\(resolvedSettings.photoDimensions.width)x\(resolvedSettings.photoDimensions.height)")
        DispatchQueue.main.async { self.inFlightCaptures[id]?.onExposureComplete?(endedAt) }
    }

    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let id = resolvedSettings(of: photo)
        let isRAW = photo.isRawPhoto
        let trace = captureDelegateContexts.withLock { $0[id]?.trace }
        trace?.event("photo_delegate_arrived", "av_id=\(id) error=\(error != nil)")
        if let error = error {
            Log.capture.error("delegate_process_error \(Diagnostics.errorFields(error), privacy: .public)")
            // 静态图失败 = 无可保存内容，立即以终结方式释放（即便还等着 live 视频也不必再等）。
            DispatchQueue.main.async {
                guard let request = self.inFlightCaptures[id],
                      CameraRAWCapturePolicy.acceptsDelivery(expectsRAW: request.rawFormat != nil, isRAW: isRAW) else {
                    // A deferred capture's terminal error: no final will ever be forwarded.
                    self.deferredFinalExpectations.clear(id)
                    return
                }
                self.mutateCapture(id) { $0.stillArrived = true }
                self.deliverCaptureIfReady(id: id, terminal: true)
            }
            return
        }
        let encoding = trace?.span("photo_file_data")
        let pair = livePairIdentifiers.withLock { $0[id] }
        let encoded = pair.map { photo.fileDataRepresentation(with: LivePhotoPairMetadata(id: $0)) }
        guard let imageData = encoded ?? photo.fileDataRepresentation() else {
            encoding?.end("missing_data")
            Log.capture.error("delegate_process_no_data")
            DispatchQueue.main.async {
                guard let request = self.inFlightCaptures[id],
                      CameraRAWCapturePolicy.acceptsDelivery(expectsRAW: request.rawFormat != nil, isRAW: isRAW) else {
                    // A deferred capture's terminal error: no final will ever be forwarded.
                    self.deferredFinalExpectations.clear(id)
                    return
                }
                self.mutateCapture(id) { $0.stillArrived = true }
                self.deliverCaptureIfReady(id: id, terminal: true)
            }
            return
        }
        let photoTime = photo.timestamp
        encoding?.end("ok", "bytes=\(imageData.count)")
        trace?.event("native_photo_metadata", CameraPhotoDiagnostics.fields(imageData: imageData,
            resolvedDimensions: photo.resolvedSettings.photoDimensions))
        Log.capture.info("delegate_process_ok bytes=\(imageData.count)")

        // CIImage(data:) in applyLUTPreservingMetadata already applies EXIF orientation,
        // so we pass raw data directly — no need for a separate rotate+encode step.
        // 静态图到达：记下数据 + 标记到位，立即尝试交付。**非 live：onData 立即触发，启动后处理；
        // live：onShutterReady 在此触发放开快门，onData 等视频再触发**——deliverCaptureIfReady 内分流。
        DispatchQueue.main.async {
            guard let request = self.inFlightCaptures[id],
                  CameraRAWCapturePolicy.acceptsDelivery(expectsRAW: request.rawFormat != nil, isRAW: isRAW) else {
                // Deferred 成片晚到：request 已在代理图时交付移除。转发给持久层与 PhotoKit 回读竞速，
                // 而不是让 worker 全尺寸回读同一份字节。
                if let expectation = self.deferredFinalExpectations.consume(id) {
                    Log.capture.info("deferred_final_forwarded bytes=\(imageData.count) capture=\(expectation.captureID.uuidString, privacy: .public)")
                    expectation.handler(imageData)
                }
                return
            }
            self.mutateCapture(id) { $0.stillData = imageData; $0.stillArrived = true }
            self.collectLivePhotoMovie(id: id, photoTime: photoTime)
            self.deliverCaptureIfReady(id: id, terminal: false)
        }
    }

    /// AVF 保证的"必然终结"回调——无论 capture 成功、失败、还是被系统中断（来电 / 切后台 /
    /// stopSession 撞期）都会最后调用一次，是 Apple 推荐的拍照清理挂载点。
    /// Native still completion terminates ordinary captures. A successful Live request
    /// continues until the rolling movie finishes; native errors still release it immediately.
    nonisolated func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        if let error = error {
            Log.capture.error("delegate_finish_capture_error \(Diagnostics.errorFields(error), privacy: .public)")
        }
        let id = resolvedSettings.uniqueID
        let failed = error != nil
        endFillLight(for: id, output: output)
        DispatchQueue.main.async {
            // The native capture sequence is complete; a forwarded final either already happened
            // or never will. Bounded lifetime also clears strays when delegates never arrive.
            self.deferredFinalExpectations.clear(id)
            guard let request = self.inFlightCaptures[id] else { return }
            if failed || !request.expectsLiveMovie || request.movieArrived {
                self.deliverCaptureIfReady(id: id, terminal: true)
            }
        }
    }

    @MainActor
    private func collectLivePhotoMovie(id: Int64, photoTime: CMTime) {
        guard let request = inFlightCaptures[id], request.expectsLiveMovie,
              request.movieTask == nil, let url = request.pendingMovieURL else { return }
        let buffer = livePhotoBuffer
        let angle = request.admission.rotationAngle.map { CGFloat($0) } ?? 90
        let task = Task { @MainActor [self] in
            do {
                let result = try await buffer.movie(at: photoTime, rotation: angle, url: url, audio: request.includesLiveAudio, pairID: request.admission.id)
                guard self.inFlightCaptures[id] != nil else {
                    try? FileManager.default.removeItem(at: result.url)
                    return
                }
                self.mutateCapture(id) {
                    $0.movieURL = result.url
                    $0.photoDisplayTime = result.photoDisplayTime
                    $0.movieArrived = true
                }
                request.trace.event("live_buffer_movie_ready", "display_s=\(result.photoDisplayTime.seconds)")
                self.deliverCaptureIfReady(id: id, terminal: false)
            } catch {
                request.trace.event("live_buffer_movie_failed", Diagnostics.errorFields(error))
                self.mutateCapture(id) { $0.movieArrived = true }
                self.deliverCaptureIfReady(id: id, terminal: false)
            }
        }
        mutateCapture(id) { $0.movieTask = task }
    }

    /// 从 AVCapturePhoto 取回它所属拍照的 uniqueID（didFinishProcessingPhoto 不直接给 resolvedSettings）。
    nonisolated private func resolvedSettings(of photo: AVCapturePhoto) -> Int64 {
        photo.resolvedSettings.uniqueID
    }

    /// 原地修改某个在途 request（不存在则 no-op）。仅 @MainActor。
    @MainActor
    private func mutateCapture(_ id: Int64, _ body: (inout CaptureRequest) -> Void) {
        guard var req = inFlightCaptures[id] else { return }
        body(&req)
        inFlightCaptures[id] = req
    }

    /// 拍照交付——幂等，按 uniqueID 定位。两个独立信号：
    ///   1. onShutterReady：静态图完成早期落盘（或终结）+ 闪光灯 AE/WB 已还原 → 立即放开快门。**不等 live 视频。**
    ///   2. onData：凑齐本次要求的交付物（非 live：静态图；live：静态图 + 动态视频）→ 启动后处理。
    /// 两者各只触发一次（shutterReleased / resultDelivered 幂等守卫）。一旦 onData 交付即把 request
    /// 移出 inFlightCaptures；多个 delegate 回调重入直接被守卫挡掉。
    /// - terminal: didFinishCaptureFor 兜底调用时为 true，强制交付（即便交付物未齐）。
    @MainActor
    private func deliverCaptureIfReady(id: Int64, terminal: Bool, failure: CameraCaptureFailure? = nil) {
        guard var req = inFlightCaptures[id] else { return }

        if terminal, let output = graph?.photo { endFillLight(for: id, output: output) }
        req.terminalReceived = req.terminalReceived || terminal
        if req.failure == nil { req.failure = failure }
        if req.isCheckpointingStill { inFlightCaptures[id] = req; return }
        if !req.stillCheckpointed, let imageData = req.stillData, let checkpoint = req.onStillCaptured {
            req.isCheckpointingStill = true
            inFlightCaptures[id] = req
            let still = CaptureStill(imageData: imageData, pendingLivePhotoMovieURL: req.pendingMovieURL,
                deferredPhoto: req.deferredPhoto)
            Task { @MainActor [weak self] in
                await checkpoint(still)
                self?.mutateCapture(id) {
                    $0.isCheckpointingStill = false
                    $0.stillCheckpointed = true
                }
                self?.deliverCaptureIfReady(id: id, terminal: false)
            }
            return
        }

        // 放开快门：静态图就绪（或终结）即触发，只一次。这是把「快门可再按」从「完整交付」解耦的关键——
        // live 时静态图 ~300ms 就到，配对视频的 ~1.5s 录制窗口不再卡住下一张。
        if !req.shutterReleased, req.stillArrived || req.terminalReceived {
            req.shutterReleased = true
            let admission = req.admission
            captureAdmission.withLock { _ = $0.release(admission) }
            inFlightCaptures[id] = req
            updateCaptureControls()
            req.onShutterReady()
        }

        let movieReady = !req.expectsLiveMovie || req.movieArrived
        let canDeliver = req.terminalReceived || (req.stillArrived && movieReady)

        guard canDeliver else {
            inFlightCaptures[id] = req   // Keep the shutter-release flag across Live movie delivery
            return
        }

        req.trace.event("capture_delivered", "av_id=\(id) bytes=\(req.stillData?.count ?? 0) live=\(req.movieURL != nil) terminal=\(req.terminalReceived)")
        captureDelegateContexts.withLock { $0[id] = nil }
        livePairIdentifiers.withLock { $0[id] = nil }
        inFlightCaptures[id] = nil
        // Deferred 交付：本 request 生命周期到此为止，但晚到的 24MP 成片仍要转发。注册期望，
        // didFinishProcessingPhoto 按同一 uniqueID 找回转发通道（有界生命周期，防 delegate 失联泄漏）。
        if let onFinalStill = req.onFinalStill, req.deferredPhoto != nil, !req.expectsLiveMovie {
            deferredFinalExpectations.register(id, entry: .init(captureID: req.admission.id, handler: onFinalStill))
        }
        req.movieTask?.cancel()
        updateLivePhotoBuffer()
        captureWatchdogs.removeValue(forKey: id)?.cancel()
        if inFlightCaptures.isEmpty, audioReconciliationPending { reconcileAudioInput() }
        if inFlightCaptures.isEmpty, photoDeliveryReconciliationPending { reconcilePhotoDelivery() }
        guard !req.resultDelivered else { return }
        req.resultDelivered = true
        if let data = req.stillData {
            req.onData(.success(CaptureResult(
                imageData: data,
                livePhotoMovieURL: req.movieURL,
                photoDisplayTime: req.photoDisplayTime,
                requestedLive: req.expectsLiveMovie,
                deferredPhoto: req.deferredPhoto
            )))
        } else {
            // 静态图缺失 = 整次拍摄作废，caller 收到失败后提前返回——已到达的 live 源视频
            // 不会随 result 传出去，必须在此就地删除，否则永久滞留 tmp。
            if let movie = req.movieURL {
                try? FileManager.default.removeItem(at: movie)
            }
            req.onData(.failure(req.failure ?? .imageUnavailable))
        }
    }
}

/// Flatten the camera's encoded photo with its pairing metadata in one pass.
private final class LivePhotoPairMetadata: NSObject, AVCapturePhotoFileDataRepresentationCustomizer {
    let id: UUID
    init(id: UUID) { self.id = id }

    func replacementMetadata(for photo: AVCapturePhoto) -> [String: Any]? {
        var metadata = photo.metadata
        var maker = metadata[kCGImagePropertyMakerAppleDictionary as String] as? [String: Any] ?? [:]
        maker["17"] = id.uuidString
        metadata[kCGImagePropertyMakerAppleDictionary as String] = maker
        return metadata
    }
}
