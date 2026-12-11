import SwiftUI
import SwiftData
import UIKit
import Foundation
import AVKit
import os

// MARK: - 拍摄页（SwiftUI shell）
//
// CameraView owns presentation and selection. CameraCoordinator owns shutter orchestration;
// CameraManager owns native hardware, and MetalPreview owns renderer/view integration.

struct CameraView: View {
    @Environment(\.usesAdaptivePhoneToolbar) private var usesSystemToolbar
    let source: FilmSource
    var filmSettings: FilmPageSettings? = nil
    @Environment(\.colorScheme) private var appColorScheme
    @AppStorage(AppAppearance.cameraKey) private var cameraAppearance = AppAppearance.automatic
    @StateObject private var cameraManager = CameraManager()

    var body: some View {
        ActiveCameraView(source: source, filmSettings: filmSettings, manager: cameraManager,
            workspaceScheme: cameraAppearance.scheme ?? .dark)
            .cameraButtonOnlyNavigation(showsToolbar: usesSystemToolbar, onInterfaceOrientation: cameraManager.updatePreviewInterfaceOrientation)
            .cameraDestinationSafeArea()
            .modifier(CameraColorScheme(scheme: cameraAppearance.scheme ?? appColorScheme))
            .statusBarHidden()
            .persistentSystemOverlays(.hidden)
    }
}

private struct ActiveCameraView: View {
    /// 当前胶片源；预览 LUT 与胶片封面随选择更新，最近照片独立于胶片选择。
    @Environment(\.usesAdaptivePhoneToolbar) private var usesSystemToolbar
    @State private var source: FilmSource
    @ObservedObject private var filmSettings: FilmPageSettings
    @AppStorage("photoCaptureMode") private var savedCaptureMode = PhotoCaptureMode.quality
    @AppStorage(PhotoCaptureMode.hdrPreferenceKey) private var hdrEnabled = PhotoCaptureMode.hdrEnabledByDefault
    /// 曲线目录同时提供当前选择、默认曲线显隐及用户自定义曲线。
    @EnvironmentObject private var curveLibrary: FilmCurveLibrary
    /// Picker 候选列表里需要展示用户导入的自定义 LUT；CameraView 自己持有 @Query 直接喂给 strip。
    @Query(sort: \CustomLUT.createdAt, order: .reverse) private var customLUTs: [CustomLUT]
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var cameraColorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var cameraManager: CameraManager
    let workspaceScheme: ColorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(ShutterFeedbackPreferences.animationKey) private var shutterAnimationEnabled = ShutterFeedbackPreferences.animationEnabledByDefault
    @AppStorage(ShutterFeedbackPreferences.soundKey) private var shutterSound = ShutterSoundMode.automatic
    @State private var shutterExposure: ShutterExposure?
    @StateObject private var coordinator: CameraCoordinator
    @ObservedObject private var capturePipeline = CapturePipeline.shared
    @State private var preparedLUT: (key: String, lut: CubeLUT, texture: PreviewLUTTexture,
        profile: FilmRenderProfile, adjustment: ResolvedCameraColorAdjustment?, resource: PhotoFilmResource)?
    @State private var lutPreparationCadence = CameraAdjustmentCadence()
    @State private var previewLUTRequests: AsyncStream<Void>.Continuation?
    @State private var entryRetryRevision: UInt64 = 0
    @State private var preparedPickerCovers: [FilmPreset: UIImage] = [:]
    @State private var whiteBalanceCompensation = CameraWhiteBalanceCompensation()
    @State private var shutterPressed = false
    /// 拍照 pipeline 完成时立即 push 进来的 成片缩略图 hint（避免等 @Query 通知链 ~300-500ms）。
    /// RecentPhotosBadge 观察全部拍摄记录；切换胶片保留最新缩略图。
    @State private var lastPhotoThumbnail: RecentPhotoThumbnail?
    @State private var isReviewingPhotos = false
    @State private var focusPoint: CGPoint? = nil
    @State private var showFocusIndicator = false
    @State private var focusReticleRevision = 0
    /// tap+drag 手势状态：值为 nil 表示当前没有进行中的手势——onEnded 时清空。
    @State private var dragStartLocation: CGPoint? = nil
    /// 进入 EV 模式时记录的基线 bias。新 bias = 基线 + drag delta，让"活动对焦下继续微调"是连续的，
    /// 而不是每次手势从 0 开始（否则用户拖到 +0.8 后再来一次小调整就被打回 0 附近，体感很糟）。
    @State private var biasAtDragStart: Float = 0
    /// 本次手势是否由触摸落下时主动展示了 reticle。关键用途：onEnded 未判定为点按或补偿时，
    /// 仅在 didShowReticleThisGesture==true 才撤销 reticle——避免把上一次活动对焦的 reticle 误抹掉。
    @State private var didShowReticleThisGesture = false
    /// 胶片与曲线面板展开状态。选择后保持展开，以便连续比较。
    @State private var showFilmPicker = false
    /// 从相机曲线条直接进入管理页；保存后曲线条和实时预览由 EnvironmentObject 自动刷新。
    @State private var showCurveManager = false
    @State private var previewGestureRouting = PreviewGestureRouting()
    @State private var temperatureDrag: TemperatureCompensationDrag?
    @State private var gestureOrientation: UIDeviceOrientation = .portrait
    @GestureState private var previewGestureActive = false

    init(source: FilmSource, filmSettings: FilmPageSettings?, manager: CameraManager, workspaceScheme: ColorScheme) {
        _source = State(initialValue: source.selectableSource ?? .preset(.kodakPortra400))
        _filmSettings = ObservedObject(wrappedValue: filmSettings ?? .shared)
        _cameraManager = ObservedObject(wrappedValue: manager)
        _coordinator = StateObject(wrappedValue: CameraCoordinator(camera: manager, pipeline: CapturePipeline.shared) { date in
            let timeZone = TimeZone.current
            Task(priority: .utility) { await ShootingActivityStore.shared.recordShutter(at: date, timeZone: timeZone) }
        })
        self.workspaceScheme = workspaceScheme
    }

    var body: some View {
        let baseKey = basePreviewLUTKey
        let lookKey = ColorTemperatureLUT.cacheKey(baseKey: baseKey, adjustment: whiteBalanceCompensation.adjustment)
        let preparationID = previewLUTPreparationID(baseKey: baseKey)
        let presentationKey = preparedLUT?.key == lookKey ? lookKey : nil
        GeometryReader { geometry in
            cameraContent(in: geometry)
        }
        .onAppear {
            Diagnostics.start()
            let manager = cameraManager
            DiagnosticWatchdog.shared.addCamera(id: manager.diagnostics.id, flow: manager.flowDiagnostics) { [weak manager] in manager?.previewHealth() }
            manager.diagnostics.event("camera_view_appear")
            cameraManager.setEntrySceneActive(scenePhase == .active)
            cameraManager.setReviewingPhotos(isReviewingPhotos)
            cameraManager.updateEntryPipelineReady(capturePipeline.isPrepared)
            cameraManager.updateEntryLUT(expectedKey: previewLUTKey, preparedKey: preparedLUT?.key)
            cameraManager.setShutterSound(shutterSound)
            cameraManager.setPhotoCaptureMode(captureMode)
            if !screenshotPreview { cameraManager.requestCameraPermission() }
        }
        .task(id: source.id) {
            UserDefaults.standard.set(source.id, forKey: CameraLaunchRequest.lastFilmKey)
            if #available(iOS 18, *) {
                let presetID: String?
                if case .preset(let preset) = source { presetID = preset.id } else { presetID = nil }
                try? await OpenCameraIntent.updateAppContext(presetID)
            }
        }
        .onChange(of: shutterSound) { _, mode in cameraManager.setShutterSound(mode) }
        .onChange(of: shutterAnimationEnabled) { _, enabled in
            if !enabled { shutterExposure = nil }
        }
        .onChange(of: captureMode) { _, mode in
            cameraManager.setPhotoCaptureMode(mode)
        }
        .onChange(of: cameraManager.flashMode) { _, mode in
            cameraManager.diagnostics.event("flash_changed", "mode=\(mode.rawValue)")
        }
        .onChange(of: coordinator.isShutterBusy) { _, busy in
            cameraManager.diagnostics.event("camera_controls_changed", "shutter_busy=\(busy) readiness=\(cameraManager.readiness.logValue)")
        }
        .task(id: shutterExposure?.id) {
            guard let exposure = shutterExposure else { return }
            do {
                if exposure.waitsForLivePreview {
                    let resumedAt = try await exposure.waitForLivePreview(from: cameraManager) {
                        shutterExposure?.id == exposure.id ? shutterExposure?.nativeExposureEndedAt : nil
                    }
                    guard shutterExposure?.id == exposure.id else { return }
                    shutterExposure?.previewResumedAt = resumedAt
                }
                let deadline = exposure.startedAt + ShutterExposure.lifetime
                try await Task.sleep(for: .seconds(max(0, deadline - CACurrentMediaTime())))
            } catch { return }
            if shutterExposure?.id == exposure.id { shutterExposure = nil }
        }
        .onChange(of: previewGestureActive) { _, active in
            if !active { resetPreviewGesture() }
        }
        .onChange(of: lookKey) { _, key in
            cameraManager.updateEntryLUT(expectedKey: key, preparedKey: preparedLUT?.key)
            previewLUTRequests?.yield(())
        }
        .onChange(of: capturePipeline.isPrepared) { _, ready in
            cameraManager.updateEntryPipelineReady(ready)
        }
        .task(id: preparationID) {
            await preparePreviewLUTs(id: preparationID)
        }
        .task(id: presentationKey) {
            if let presentationKey { await waitForCurrentLookPresentation(key: presentationKey) }
        }
        .onReceive(capturePipeline.$lastCompletion) { completion in
            guard let completion,
                  (lastPhotoThumbnail?.captureDate ?? .distantPast) <= completion.captureDate else { return }
            lastPhotoThumbnail = RecentPhotoThumbnail(id: completion.id,
                image: completion.thumbnail, captureDate: completion.captureDate, captureID: completion.captureID)
        }
        .onDisappear {
            shutterExposure = nil
            cameraManager.diagnostics.event("camera_view_disappear")
            DiagnosticWatchdog.shared.removeCamera(id: cameraManager.diagnostics.id)
            cameraManager.stopSession()
        }
        // 后台/前台切换：按 Home 键 / 切到其他 app → pause；回前台 → resume。
        // 不在 .background 完整 stopSession，因为 onDisappear 没触发（页面仍在导航栈），
        // 只调 pauseSessionForBackground 释放摄像头硬件，配置/observers 全部保留。
        // 没有这条监听，回前台只看到黑屏（pixelBuffer 是 stale 的）+ session 不再产帧。
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active { shutterExposure = nil }
            cameraManager.setEntrySceneActive(newPhase == .active)
            switch newPhase {
            case .background:
                cameraManager.pauseSessionForBackground()
            case .inactive:
                break
            case .active:
                cameraManager.resumeSessionIfPossible()
            @unknown default:
                break
            }
        }
        // Camera Control 硬件快门按钮（iPhone 16+）
        .cameraShutterEvent { Task { await capturePhoto() } }
        .alert("Capture failed", isPresented: Binding(
            get: { coordinator.error != nil },
            set: { if !$0 { coordinator.error = nil } }
        )) {
            if preparedLUT?.key != previewLUTKey {
                Button("Try Again") { retryCameraEntry() }
            }
            Button("OK", role: .cancel) { coordinator.error = nil }
        } message: {
            Text(coordinator.error ?? "")
        }
        .sheet(isPresented: $showCurveManager) {
            NavigationStack {
                FilmCurveLibraryView(showsDoneButton: true)
            }
        }
    }

    private func cameraContent(in geometry: GeometryProxy) -> some View {
        let division = geometry.displayDivision
        let size = geometry.size
        let usesOverlay = sizeClass == .regular && size.width >= 600 && size.height >= 500
        let usesDuoInnerDisplay = UIDevice.current.userInterfaceIdiom == .phone && (division != nil || usesOverlay)
        let workspace = usesDuoInnerDisplay ? CameraWorkspaceGeometry(size: size, fold: division) : nil
        let isTabletop = workspace?.posture == .tabletop
        let presets = pickerCoverPresets(isVisible: showFilmPicker || isTabletop)
        let usesSideControls = size.width > size.height && !usesOverlay
        let usesStack = workspace == nil && !usesOverlay && !usesSideControls
        return ZStack {
            (workspace == nil ? cameraBackground : workspaceBackground).ignoresSafeArea()
            if let workspace {
                cameraWorkspace(workspace)
            } else if usesOverlay {
                wideCameraContent
                    .overlay { wideBackButton }
            } else if usesSideControls {
                let controlWidth = min(230, size.width * 0.36)
                if let columns = DisplayDivision.columns(in: size, trailingWidth: controlWidth, gap: 8) {
                    splitCameraContent(in: columns)
                }
            } else if usesSystemToolbar {
                phoneCaptureContent
            } else {
                IPhoneCameraPage(showsPicker: showFilmPicker, reduceMotion: reduceMotion) {
                    cameraTools
                } content: {
                    phoneCaptureContent
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if usesSystemToolbar {
                ToolbarItem(placement: .cancellationAction) { CameraBackButton(inToolbar: true) }
                if screenshotPreview || cameraManager.entryPreparation.failure == nil {
                    ToolbarItemGroup(placement: .primaryAction) {
                        permissionButtons.disabled(!isCaptureInterfaceReady)
                        if LivePhotoEncoderConfiguration.isSupported { livePhotoControl(compact: true) }
                        flashControl(compact: true)
                    }
                }
            }
        }
        .onChange(of: usesDuoInnerDisplay, initial: true) { _, usesInner in
            cameraManager.usesDuoInnerDisplay = usesInner
        }
        .onChange(of: isTabletop, initial: true) { _, isTabletop in
            cameraManager.usesLandscapeViewfinder = isTabletop
        }
        .task(id: presets) {
            await preparePickerCovers(presets)
        }
        .modifier(shutterTransition(corner: 12, isActive: usesStack))
        .accessibilityHidden(!screenshotPreview && cameraManager.entryPreparation.failure != nil)
        .overlay {
            if !screenshotPreview, let failure = cameraManager.entryPreparation.failure {
                cameraPreparationError(failure)
                    .overlay(alignment: .topLeading) {
                        if !usesSystemToolbar { CameraBackButton().padding(16) }
                    }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: cameraManager.entryPreparation.failure)
    }

    private var phoneCaptureContent: some View {
        iPhoneCameraContent
            .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
            .safeAreaInset(edge: .bottom, spacing: 0) { captureBar }
    }

    // A solid viewfinder makes the layout visible on simulators without a camera.
    private static let screenshotPreview: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.arguments.contains("--duo-layout-screenshot")
        #else
        false
        #endif
    }()

    private var screenshotPreview: Bool { Self.screenshotPreview }

    private var screenshotFocalInfo: DeviceFocalInfo {
        guard screenshotPreview else { return cameraManager.focalInfo }
        return DeviceFocalInfo(options: [13, 24, 35, 48, 75, 100].map { FocalLengthOption($0) },
            constituents: [], primaryNativeMm: 24)
    }

    private var isCaptureInterfaceReady: Bool {
        if screenshotPreview { return true }
        return cameraManager.entryPreparation.isPreviewRevealed && cameraManager.readiness == .ready
    }

    private var shutterImage: UIImage? {
        guard let id = shutterExposure?.id else { return nil }
        if let preview = capturePipeline.lastPreview, preview.id == id { return preview.image }
        if let completion = capturePipeline.lastCompletion, completion.captureID == id { return completion.thumbnail }
        return nil
    }

    private func shutterTransition(corner: CGFloat, isActive: Bool = true) -> CameraShutterTransition {
        CameraShutterTransition(exposure: isActive ? shutterExposure : nil, image: shutterImage,
            viewfinderCorner: corner, badgeRotation: controlRotationAngle, reduceMotion: reduceMotion,
            onBadgeReveal: { id in
                guard shutterExposure?.id == id else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { shutterExposure?.badgeSnapshot = nil }
            })
    }

    private var cameraBackground: Color { cameraColorScheme == .light ? .white : .black }
    private var workspaceBackground: Color { Color(white: workspaceScheme == .light ? 0.96 : 0.035) }

    private var cameraTools: some View {
        Group {
            if showsPermissionControls { permissionControls }
            if LivePhotoEncoderConfiguration.isSupported { livePhotoControl(compact: true) }
            flashControl(compact: true)
        }
        .disabled(!isCaptureInterfaceReady)
        .animation(.easeOut(duration: 0.18), value: permissionControlCount)
    }

    private var captureBar: some View {
        captureBar(showsRecentPhoto: true, showsFilmButton: true)
    }

    private func captureBar(showsRecentPhoto: Bool, showsFilmButton: Bool) -> some View {
        let sideSize: CGFloat = sizeClass == .regular ? 56 : 46
        return IPhoneCameraCaptureBar {
            if showsRecentPhoto {
                recentPhotosControl
            } else {
                Color.clear.frame(width: sideSize, height: 1)
            }
        } shutter: {
            shutterControl
        } filmPicker: {
            if showsFilmButton {
                filmPickerControl
            } else {
                Color.clear.frame(width: sideSize, height: 1)
            }
        }
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
        .opacity(isCaptureInterfaceReady ? 1 : 0.42)
        .animation(.easeOut(duration: 0.2), value: isCaptureInterfaceReady)
    }

    private func cameraWorkspace(_ workspace: CameraWorkspaceGeometry) -> some View {
        let controls = workspace.controls
        let isTabletop = workspace.posture == .tabletop
        let preview = workspace.preview(aspect: cameraManager.previewAspectRatio)
        let captureEnabled = isCaptureInterfaceReady && !coordinator.isShutterBusy
        let pickerStyle = CameraPickerStyle.iPadOverlay
        let pickerFrame = workspace.picker(height: 2 * pickerStyle.rowHeight(for: sizeClass) + 12)
        let showsOverlayPicker = showFilmPicker && !isTabletop
        let pickerObstruction = showsOverlayPicker
            ? pickerFrame.offsetBy(dx: -preview.minX, dy: -preview.minY) : nil

        return ZStack {
            viewfinder(obscuredBy: pickerObstruction, cornerRadius: 6, exposureAlignment: .top,
                aspect: isTabletop ? 1 / CameraFraming.portraitAspect : nil, showsControls: !isTabletop)
                .frame(width: preview.width, height: preview.height)
                .position(x: preview.midX, y: preview.midY)
                .allowsHitTesting(captureEnabled)

            if isTabletop {
                VStack(spacing: 0) {
                    tabletopAdjustments
                    Spacer(minLength: 0)
                    workspaceCaptureDeck(showsRecentPhoto: true, showsFilmButton: false)
                    Spacer(minLength: 0)
                    workspaceLooks(style: pickerStyle)
                        .frame(maxWidth: PageLayout.cameraControlsWidth)
                        .padding(.bottom, 8)
                }
                .frame(width: controls.width, height: controls.height)
                .position(x: controls.midX, y: controls.midY)
            } else {
                if let review = workspace.photoReview {
                    recentPhotosControl(pageSize: review.insetBy(dx: 16, dy: 16).size)
                        .frame(width: review.width, height: review.height)
                        .background(.primary.opacity(0.035))
                        .position(x: review.midX, y: review.midY)
                }

                workspaceCaptureDeck(showsRecentPhoto: workspace.photoReview == nil, showsFilmButton: true)
                    .frame(width: workspace.captureDeck.width, height: workspace.captureDeck.height)
                    .position(x: workspace.captureDeck.midX, y: workspace.captureDeck.midY)

                if showsOverlayPicker {
                    workspaceLooks(style: pickerStyle)
                        .frame(width: pickerFrame.width, height: pickerFrame.height)
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                        .clipShape(.rect(cornerRadius: 16))
                        .position(x: pickerFrame.midX, y: pickerFrame.midY)
                        .transition(.opacity)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.20), value: showsOverlayPicker)
        .modifier(shutterTransition(corner: 6))
        .environment(\.colorScheme, workspaceScheme)
    }

    private var tabletopAdjustments: some View {
        let exposureBounds = cameraManager.exposureRange.bounds
        return HStack(alignment: .top, spacing: 24) {
            VStack(spacing: 0) {
                exposureControl
                if exposureBounds.lowerBound < exposureBounds.upperBound {
                    Slider(value: Binding(get: { cameraManager.exposureBias }, set: cameraManager.setExposureBias),
                        in: exposureBounds) {
                        Text("Exposure compensation")
                    }
                    .accessibilityIdentifier("camera.exposure_slider")
                }
            }
            .frame(maxWidth: .infinity)

            VStack(spacing: 0) {
                temperatureControl
                Slider(value: Binding(get: { whiteBalanceCompensation.temperature }, set: {
                    whiteBalanceCompensation.setTemperature($0)
                }), in: CameraWhiteBalanceCompensation.range, step: CameraWhiteBalanceCompensation.step) {
                    Text("Color temperature compensation")
                }
                .accessibilityIdentifier("camera.temperature_slider")
            }
            .frame(maxWidth: .infinity)
        }
        .tint(CameraPalette.accent(for: workspaceScheme))
        .padding(.horizontal, 16)
        .frame(maxWidth: 480)
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
    }

    private func workspaceCaptureDeck(showsRecentPhoto: Bool, showsFilmButton: Bool) -> some View {
        VStack(spacing: 0) {
            focalLengthControl()
                .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
            captureBar(showsRecentPhoto: showsRecentPhoto, showsFilmButton: showsFilmButton)
        }
        .frame(maxWidth: 420)
    }

    private func workspaceLooks(style: CameraPickerStyle) -> some View {
        VStack(spacing: 4) {
            filmCurvePicker(style: style)
            filmSourcePicker(style: style)
        }
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
    }

    private func splitCameraContent(in division: DisplayDivision) -> some View {
        let viewfinderFrame = division.first.insetBy(dx: 10, dy: 0)
        let controls = division.second
        return ZStack {
            VStack(spacing: 4) {
                if !usesSystemToolbar {
                    HStack(spacing: 4) {
                        CameraBackButton()
                        Spacer(minLength: 0)
                        cameraTools
                    }
                    .buttonStyle(.plain)
                    .cameraGlassGroup(spacing: 4)
                }
                GeometryReader { space in
                    let preview = CameraFraming.centeredCrop(in: CGRect(origin: .zero, size: space.size),
                        aspect: cameraManager.previewAspectRatio)
                    viewfinder()
                        .frame(width: preview.width, height: preview.height)
                        .position(x: preview.midX, y: preview.midY)
                        .allowsHitTesting(isCaptureInterfaceReady && !coordinator.isShutterBusy)
                }
            }
            .frame(width: viewfinderFrame.width, height: viewfinderFrame.height)
            .position(x: viewfinderFrame.midX, y: viewfinderFrame.midY)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                focalLengthControl()
                    .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
                captureBar
                if showFilmPicker {
                    ScrollView(.vertical) {
                        VStack(spacing: 2) {
                            filmCurvePicker(style: .iPhoneCamera)
                            filmSourcePicker(style: .iPhoneCamera)
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: 2 * CameraPickerStyle.iPhoneCamera.rowHeight(for: sizeClass) + 2)
                    .padding(.horizontal, 8)
                    .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
                    .transition(.opacity)
                }
                Spacer(minLength: 0)
            }
            .frame(width: controls.width, height: controls.height)
            .position(x: controls.midX, y: controls.midY)
        }
        .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: showFilmPicker)
        .modifier(shutterTransition(corner: 12))
    }

    private var iPhoneCameraContent: some View {
        IPhoneCameraLayout(showsPicker: showFilmPicker) {
            viewfinder()
        } focalLengths: {
            focalLengthControl()
        } pickerRows: {
            filmCurvePicker(style: .iPhoneCamera)
            filmSourcePicker(style: .iPhoneCamera)
        }
    }

    private var wideBackButton: some View {
        GeometryReader { geometry in
            let layout = IPadCameraLayoutGeometry(size: geometry.size, aspect: cameraManager.previewAspectRatio,
                pickerHeight: IPadCameraLayoutGeometry.pickerHeight(for: sizeClass),
                toolCount: iPadToolCount,
                zoomCount: screenshotFocalInfo.options.count)
            CameraBackButton(hitSize: 52)
                .position(layout.back)
                .animation(reduceMotion ? nil : .smooth(duration: 0.26), value: screenshotFocalInfo.options.count)
        }
    }

    private var wideCameraContent: some View {
        IPadCameraLayout(aspect: cameraManager.previewAspectRatio, showsPicker: showFilmPicker,
            toolCount: iPadToolCount,
            zoomCount: screenshotFocalInfo.options.count,
            permissionCount: permissionControlCount,
            shutterTransition: shutterTransition(corner: 0)) { layout in
            viewfinder(obscuredBy: showFilmPicker
                ? layout.picker.offsetBy(dx: -layout.preview.minX, dy: -layout.preview.minY) : nil, cornerRadius: 0)
        } tools: { axis in
            IPadCameraTools(axis: axis) {
                flashControl(compact: axis == .horizontal)
                if LivePhotoEncoderConfiguration.isSupported {
                    livePhotoControl(compact: axis == .horizontal)
                }
                filmPickerButton(size: axis == .horizontal ? 44 : 56)
            }
            .buttonStyle(.plain)
        } shutter: {
            shutterControl
        } recentPhoto: {
            recentPhotosControl
        } zoom: {
            focalLengthControl(axis: .vertical)
        } picker: {
            IPadCameraLookPanel {
                filmCurvePicker(style: .iPadOverlay)
            } films: {
                filmSourcePicker(style: .iPadOverlay)
            }
        } overlays: { layout in
            Group {
                if showsExposureControl {
                    exposureControl
                        .position(layout.exposurePosition)
                        .transition(.opacity)
                }
            }
            .animation(.easeOut(duration: 0.16), value: showsExposureControl)

            if !layout.permissions.isEmpty {
                permissionControls
                    .position(x: layout.permissions.midX, y: layout.permissions.midY)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: permissionControlCount)
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
        .allowsHitTesting(isCaptureInterfaceReady && !coordinator.isShutterBusy)
    }

    private func viewfinder(obscuredBy picker: CGRect? = nil, cornerRadius: CGFloat = 12,
                            exposureAlignment: Alignment = .topLeading, aspect: CGFloat? = nil,
                            showsControls: Bool = true) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                // Give the iris a full viewport before the async LUT mounts the renderer.
                Color.clear
                if screenshotPreview {
                    Color(red: 0.25, green: 0.41, blue: 0.42)
                        .clipShape(.rect(cornerRadius: cornerRadius))
                        .accessibilityIdentifier("camera.viewfinder")
                } else if let preparedLUT {
                    RealtimePreviewView(
                        manager: cameraManager,
                        resourcesReady: cameraManager.entryPreparation.resourcesReady,
                        lutCacheKey: preparedLUT.texture.key,
                        presentedLookKey: preparedLUT.key,
                        preparedLUT: preparedLUT.texture,
                        lutIntensity: CameraCapturePolicy.defaultLUTIntensity,
                        grain: preparedLUT.profile.grain,
                        optics: preparedLUT.profile.optics,
                        chromatic: preparedLUT.profile.effectiveChromatic,
                        isContentVisible: !isReviewingPhotos
                    )
                        .id(entryRetryRevision)
                        .clipShape(.rect(cornerRadius: cornerRadius))
                        .contentShape(Rectangle())
                        .gesture(unifiedPreviewGesture(viewportSize: geometry.size))
                        .accessibilityElement()
                        .accessibilityLabel("Color temperature compensation")
                        .accessibilityValue(whiteBalanceCompensation.temperature == 0
                            ? String(localized: "Auto") : CameraFocusOverlay.reading(whiteBalanceCompensation.temperature))
                        .accessibilityHint("Double-tap to focus and reset color temperature.")
                        .accessibilityAction {
                            let size = geometry.size
                            focusPreview(at: CGPoint(x: size.width / 2, y: size.height / 2), in: size)
                        }
                        .accessibilityAdjustableAction { direction in
                            guard !coordinator.isShutterBusy else { return }
                            let step = CameraWhiteBalanceCompensation.step
                            switch direction {
                            case .increment: whiteBalanceCompensation.setTemperature(whiteBalanceCompensation.temperature + step)
                            case .decrement: whiteBalanceCompensation.setTemperature(whiteBalanceCompensation.temperature - step)
                            @unknown default: break
                            }
                        }
                }

                if showsControls, showFocusIndicator, let point = focusPoint {
                    CameraFocusOverlay(point: point, viewport: geometry.size,
                        orientation: controlOrientation, picker: picker, revision: focusReticleRevision,
                        exposure: cameraManager.exposureBias, exposureRange: cameraManager.exposureRange,
                        temperature: whiteBalanceCompensation.temperature,
                        showsTemperature: cameraManager.isFocusLocked || isAdjustingTemperature,
                        adjustingExposure: isAdjustingExposure, adjustingTemperature: isAdjustingTemperature)
                }
            }
            .overlay(alignment: exposureAlignment) {
                Group {
                    if showsControls && cornerRadius > 0 && showsExposureControl {
                        exposureControl
                            .padding(.horizontal, 10)
                            .padding(.top, 10)
                            .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.16), value: showsExposureControl)
            }
            .overlay {
                CameraEntryViewfinderCover(isOpen: screenshotPreview || cameraManager.entryPreparation.isPreviewRevealed,
                    shutterAnimationEnabled: shutterAnimationEnabled)
                    .clipShape(.rect(cornerRadius: cornerRadius))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // Keep the preview aligned with the still's aspect at every display size.
        .aspectRatio(aspect ?? cameraManager.previewAspectRatio, contentMode: .fit)
        .anchorPreference(key: ShutterAnchors.self, value: .bounds) { [.viewfinder: $0] }
    }

    private func focalLengthControl(axis: Axis = .horizontal) -> some View {
        FocalLengthStrip(
            focalInfo: screenshotFocalInfo,
            current: cameraManager.currentFocalLength,
            contentRotation: controlRotationAngle,
            axis: axis,
            isConfigured: screenshotPreview || !cameraManager.focalInfo.constituents.isEmpty,
            reduceMotion: reduceMotion
        ) { option in
            cameraManager.hapticSoft.impactOccurred()
            cameraManager.setFocalLength(option)
        }
    }

    private func filmCurvePicker(style: CameraPickerStyle) -> some View {
        FilmCurvePickerStrip(
            curves: curveLibrary.visibleCurves,
            current: selectedCurve,
            contentRotation: controlRotationAngle,
            orientation: controlOrientation,
            style: style,
            onManage: { showCurveManager = true }
        ) { curve in
            guard curveLibrary.canEdit else {
                showCurveManager = true
                return
            }
            if curve.id != selectedCurve.id {
                cameraManager.hapticSoft.impactOccurred()
                curveLibrary.select(curve)
            }
        }
    }

    private func filmSourcePicker(style: CameraPickerStyle) -> some View {
        FilmSourcePickerStrip(
            current: source,
            sources: allFilmSources,
            contentRotation: controlRotationAngle,
            orientation: controlOrientation,
            preparedCovers: preparedPickerCovers,
            style: style
        ) { newSource in
            if newSource.id != source.id {
                cameraManager.hapticSoft.impactOccurred()
                source = newSource
                // 通常 FilmHomeView 启动时已 preload；冷启动后从 picker 第一次切到某胶片
                // 也走一次保险——FilmProcessor cache 命中时零开销。曲线合成条目一并生成。
            }
            // 选择后保留面板，便于连续比较。
        }
    }

    private var recentPhotosControl: some View {
        recentPhotosControl(pageSize: nil)
    }

    private func recentPhotosControl(pageSize: CGSize?) -> some View {
        RecentPhotosBadge(
            lastThumbnailHint: $lastPhotoThumbnail,
            pendingPreview: capturePipeline.lastPreview,
            heldThumbnail: pageSize == nil && !reduceMotion ? shutterExposure?.badgeSnapshot : nil,
            isShutterBusy: coordinator.isShutterBusy && coordinator.activeShutterID != capturePipeline.lastPreview?.id,
            isProcessing: capturePipeline.lastPreview.map { capturePipeline.isProcessing($0.id) } ?? false,
            controlRotationAngle: controlRotationAngle,
            orientation: controlOrientation,
            reduceMotion: reduceMotion,
            pageSize: pageSize,
            onPresentationChanged: { reviewing in
                cameraManager.setReviewingPhotos(reviewing)
                isReviewingPhotos = reviewing
                if reviewing { shutterExposure = nil }
            }
        )
    }

    private var shutterControl: some View {
        CameraShutterButton(
            isCapturing: coordinator.isShutterBusy,
            isPreparingFilm: !screenshotPreview && (preparedLUT?.key != previewLUTKey || !cameraManager.entryPreparation.isCurrentLookRendered),
            canCapture: screenshotPreview || capturePipeline.canCapture,
            isPressed: shutterPressed
        ) {
            if !screenshotPreview { Task { await capturePhoto() } }
        }
    }

    private var filmPickerControl: some View {
        filmPickerButton(size: sizeClass == .regular ? 56 : 46)
    }

    private func filmPickerButton(size: CGFloat) -> some View {
        Button {
            cameraManager.hapticLight.impactOccurred()
            showFilmPicker.toggle()
        } label: {
            // 整块随设备方向旋转，与最近照片角标（RecentPhotosBadge）同款 rotationEffect
            // + 同款 spring，旋转手感完全一致。封面无 glass 描边，整块旋转也不会显得放大。
            FilmSourceCoverThumbnail(source: source)
                .frame(width: size, height: size)
                .overlay {
                    // 用描边标记胶片选择面板已展开。
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(CameraPalette.accent(for: cameraColorScheme).opacity(0.85), lineWidth: 1.5)
                        .opacity(showFilmPicker ? 1 : 0)
                        .animation(.easeOut(duration: 0.18), value: showFilmPicker)
                }
                .rotationEffect(controlRotationAngle)
                .animation(reduceMotion ? nil : .smooth(duration: 0.30), value: controlOrientation)
        }
        .buttonStyle(ThumbnailButtonStyle())
        .accessibilityIdentifier("camera.film_picker")
        .accessibilityLabel(Text("Switch film"))
        .accessibilityHint(showFilmPicker ? Text("Tap to close film picker") : Text("Tap to pick another film"))
    }

    private func flashControl(compact: Bool) -> some View {
        let title: LocalizedStringKey = cameraManager.flashMode == .on ? "Flash on" : "Flash off"
        return CameraCaptureToggle(isOn: cameraManager.flashMode == .on, onSymbol: "bolt.fill", offSymbol: "bolt.slash.fill",
            compact: compact, rotation: controlRotationAngle, toolbarTitle: usesSystemToolbar ? title : nil) {
            cameraManager.toggleFlashMode()
        }
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
        .opacity(isCaptureInterfaceReady ? 1 : 0.45)
        .animation(.easeOut(duration: 0.18), value: isCaptureInterfaceReady)
        .accessibilityLabel(Text(title))
        .accessibilityHint("Toggle flash")
    }

    private var isAdjustingExposure: Bool { previewGestureRouting.intent == .exposure }
    private var isAdjustingTemperature: Bool { previewGestureRouting.intent == .temperature }
    private var showsExposureControl: Bool { abs(cameraManager.exposureBias) > 0.01 || isAdjustingExposure }

    private var exposureControl: some View {
        ExposureCompensationControl(bias: cameraManager.exposureBias, setBias: cameraManager.setExposureBias)
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
    }

    private var temperatureControl: some View {
        let temperature = whiteBalanceCompensation.temperature
        let reading = temperature == 0 ? String(localized: "Auto") : CameraFocusOverlay.reading(temperature)
        return Button {
            whiteBalanceCompensation.setTemperature(0)
        } label: {
            Label(reading, systemImage: "thermometer.medium")
                .font(.caption.weight(.semibold).monospacedDigit())
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
        }
        .cameraControlSurface(interactive: true)
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
        .accessibilityIdentifier("camera.temperature")
        .accessibilityLabel("Color temperature compensation")
        .accessibilityValue(reading)
        .accessibilityAdjustableAction { direction in
            let step = CameraWhiteBalanceCompensation.step
            switch direction {
            case .increment: whiteBalanceCompensation.setTemperature(temperature + step)
            case .decrement: whiteBalanceCompensation.setTemperature(temperature - step)
            @unknown default: break
            }
        }
    }

    /// Initial entry has its own readiness timeout. A later look change also
    /// needs a bounded wait if a renderer stops presenting without a GPU error.
    private func waitForCurrentLookPresentation(key: String) async {
        guard let generation = cameraManager.entryPreparation.generation else { return }
        var timer = CameraEntryPreparation.ActiveTimer()
        timer.reset(at: ProcessInfo.processInfo.systemUptime,
            counting: scenePhase == .active && !isReviewingPhotos)
        while !Task.isCancelled, key == previewLUTKey,
              cameraManager.entryPreparation.generation == generation,
              cameraManager.entryPreparation.isRevealed,
              !cameraManager.entryPreparation.isCurrentLookRendered {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard !Task.isCancelled, key == previewLUTKey,
                  cameraManager.entryPreparation.generation == generation,
                  cameraManager.entryPreparation.isRevealed,
                  !cameraManager.entryPreparation.isCurrentLookRendered else { return }
            timer.update(at: ProcessInfo.processInfo.systemUptime,
                counting: scenePhase == .active && !isReviewingPhotos)
            if timer.elapsed >= 6 {
                cameraManager.previewDidFail(generation: generation, lutKey: key)
                return
            }
        }
    }

    private func livePhotoControl(compact: Bool) -> some View {
        let title: LocalizedStringKey = wantsLiveCapture ? "Live Photo on" : "Live Photo off"
        return CameraCaptureToggle(isOn: wantsLiveCapture, onSymbol: "livephoto", offSymbol: "livephoto.slash",
            compact: compact, rotation: controlRotationAngle, toolbarTitle: usesSystemToolbar ? title : nil) {
            cameraManager.hapticSoft.impactOccurred()
            let live = !wantsLiveCapture
            // Close capture admission synchronously before publishing the preference.
            // A shutter tap must not resolve a new mode against the previous output.
            cameraManager.setPhotoCaptureMode(.preferred(livePhoto: live, hdrEnabled: hdrEnabled))
            savedCaptureMode = live ? .livePhoto : .quality
        }
        .disabled(!isCaptureInterfaceReady || coordinator.isShutterBusy)
        .opacity(isCaptureInterfaceReady ? 1 : 0.45)
        .animation(.easeOut(duration: 0.18), value: isCaptureInterfaceReady)
        .accessibilityIdentifier("camera.live_photo")
        .accessibilityLabel(Text(title))
        .accessibilityHint("Toggle Live Photo")
    }

    private var livePhotoSoundUnavailable: Bool {
        wantsLiveCapture && cameraManager.microphonePermissionDenied
    }

    private var showsPermissionControls: Bool {
        permissionControlCount > 0
    }

    private var permissionControlCount: Int {
        (cameraManager.locationPermissionDenied ? 1 : 0) + (livePhotoSoundUnavailable ? 1 : 0)
    }

    private var permissionControls: some View {
        HStack(spacing: 4) { permissionButtons }
    }

    @ViewBuilder private var permissionButtons: some View {
        if cameraManager.locationPermissionDenied {
            permissionButton(icon: "location.slash.fill", label: "Location off",
                hint: "Open Settings and allow Location Services to geo-tag photos")
        }
        if livePhotoSoundUnavailable {
            permissionButton(icon: "mic.slash.fill", label: "Live Photo sound off",
                hint: "Microphone access is off. Turn it on in Settings to record sound.")
                .accessibilityIdentifier("camera.microphone_settings")
        }
    }

    @ViewBuilder private func permissionButton(icon: String, label: LocalizedStringKey, hint: LocalizedStringKey) -> some View {
        if usesSystemToolbar {
            Button(label, systemImage: icon, action: openAppSettings)
                .accessibilityHint(Text(hint))
        } else {
            Button(action: openAppSettings) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.orange)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(label))
            .accessibilityHint(Text(hint))
            .cameraControlSurface(interactive: true)
        }
    }

    private var selectedCurve: FilmCurve { curveLibrary.selectedCurve }
    private var captureMode: PhotoCaptureMode {
        .preferred(livePhoto: wantsLiveCapture, hdrEnabled: hdrEnabled)
    }
    private var wantsLiveCapture: Bool {
        savedCaptureMode == .livePhoto && LivePhotoEncoderConfiguration.isSupported
    }
    private var iPadToolCount: Int {
        LivePhotoEncoderConfiguration.isSupported ? 3 : 2
    }

    private func cameraPreparationError(_ failure: CameraEntryPreparation.Failure) -> some View {
        PreparationErrorScreen(
            title: cameraPreparationTitle(failure),
            systemImage: "camera.viewfinder",
            message: failure == .permissionDenied
                ? String(localized: "Allow camera access in Settings.") : nil,
            actionTitle: failure == .permissionDenied ? "Open Settings" : "Retry",
            actionIcon: failure == .permissionDenied ? "arrow.up.forward" : "arrow.clockwise",
            onAction: {
                if failure == .permissionDenied { openAppSettings() }
                else { retryCameraEntry() }
            }
        )
    }

    private func cameraPreparationTitle(_ failure: CameraEntryPreparation.Failure) -> LocalizedStringKey {
        switch failure {
        case .permissionDenied: "Camera access required"
        case .cameraUnavailable: "Camera unavailable"
        case .filmUnavailable: "Film unavailable"
        case .previewUnavailable: "Preview unavailable"
        case .timedOut: "Camera timed out"
        }
    }

    private func retryCameraEntry() {
        coordinator.error = nil
        preparedLUT = nil
        entryRetryRevision &+= 1
        cameraManager.updateEntryLUT(expectedKey: previewLUTKey, preparedKey: nil)
        cameraManager.retryEntryPreparation()
        cameraManager.setPhotoCaptureMode(captureMode)
    }
    private var basePreviewLUTKey: String {
        source.lutCacheKey(curve: selectedCurve)
    }

    private func previewLUTPreparationID(baseKey: String) -> String { "\(baseKey)#retry-\(entryRetryRevision)" }

    private var previewLUTPreparationID: String { previewLUTPreparationID(baseKey: basePreviewLUTKey) }

    private var previewLUTKey: String {
        ColorTemperatureLUT.cacheKey(baseKey: basePreviewLUTKey, adjustment: whiteBalanceCompensation.adjustment)
    }

    private func preparePreviewLUTs(id: String) async {
        guard !Task.isCancelled, id == previewLUTPreparationID else { return }
        // A drag keeps one preparation in flight and one wakeup pending. Changes to the
        // film, curve contents, or retry revision replace the entire preparation task.
        let (requests, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        previewLUTRequests = continuation
        continuation.yield(())
        defer { continuation.finish() }

        for await _ in requests {
            guard !Task.isCancelled, id == previewLUTPreparationID else { return }
            guard preparedLUT?.key != previewLUTKey else { continue }
            let requestedAt = ProcessInfo.processInfo.systemUptime
            let delay = lutPreparationCadence.delay(at: requestedAt)
            do {
                if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
                try Task.checkCancellation()
            } catch { return }
            guard id == previewLUTPreparationID else { return }
            await prepareLatestPreviewLUT(id: id, requestedAt: requestedAt)
        }
    }

    private func prepareLatestPreviewLUT(id: String, requestedAt: TimeInterval) async {
        let key = previewLUTKey
        guard preparedLUT?.key != key else { return }
        let requestedSource = source
        let requestedProfile = requestedSource.captureRenderProfile
        let curve = selectedCurve
        let curveFields = curveDiagnosticFields(curve)
        let adjustment = whiteBalanceCompensation.adjustment
        let colorFields = colorAdjustmentDiagnosticFields
        lutPreparationCadence.started(at: ProcessInfo.processInfo.systemUptime)
        let lutWait = cameraManager.diagnostics.span("camera_lut_prepare",
            "\(curveFields) \(colorFields) cadence_wait_ms=\(Diagnostics.milliseconds(since: requestedAt))")
        do {
            let resource = try await PhotoFilmResources.shared.retain(requestedSource)
            let adjustedLUT = try await ColorTemperatureLUT.shared.prepare(source: requestedSource, curve: curve, adjustment: adjustment)
            let lut = try await FilmCapturePreparation.shared.prepareRendering(for: adjustedLUT)
            let texture = try await PreviewLUTTextureCache.shared.prepare(key: key, lut: lut)
            lutWait.end("ok", "cancelled=\(Task.isCancelled)")
            let expectedKey = previewLUTKey
            guard !Task.isCancelled, id == previewLUTPreparationID,
                  key == expectedKey || (isAdjustingTemperature && preparedLUT?.key != expectedKey) else { return }
            preparedLUT = (key, lut, texture, requestedProfile, adjustment, resource)
            cameraManager.updateEntryLUT(expectedKey: expectedKey, preparedKey: key)
            cameraManager.diagnostics.event("camera_lut_ready", "dimension=\(lut.dimension) \(curveFields) \(colorFields)")
        } catch is CancellationError {
            lutWait.end("cancelled")
        } catch {
            lutWait.end("error", Diagnostics.errorFields(error))
            guard !Task.isCancelled, id == previewLUTPreparationID, key == previewLUTKey else { return }
            if error is PreviewLUTTextureCache.PreparationError {
                if cameraManager.entryPreparation.isRevealed {
                    coordinator.error = String(localized: "The camera preview could not be prepared. Please try again.")
                } else {
                    cameraManager.previewRendererUnavailable()
                }
            } else if adjustment != nil {
                whiteBalanceCompensation = CameraWhiteBalanceCompensation()
                coordinator.error = String(localized: "Color temperature could not be applied. Auto has been restored.")
            } else if !cameraManager.entryLUTPreparationFailed(key: key) {
                coordinator.error = String(localized: "This LUT is invalid or unsupported.")
            }
        }
    }

    private func curveDiagnosticFields(_ curve: FilmCurve) -> String {
        let suffix = curve.cacheKeySuffix
        return "curve_id=\(curve.id) curve_key=\(suffix.isEmpty ? "identity" : suffix)"
    }

    private var colorAdjustmentDiagnosticFields: String {
        let reading = cameraManager.automaticWhiteBalanceReading
        let compensation = whiteBalanceCompensation
        return "white_balance_backend=lut temperature_bias=\(compensation.temperature) " +
            "auto_kelvin=\(reading.map { String($0.temperature) } ?? "unavailable") auto_tint=\(reading.map { String($0.tint) } ?? "unavailable")"
    }

    private func capturePhoto() async {
        let selection = preparedLUT.map { prepared in
            let mode = captureMode
            let deferred = cameraManager.usesDeferredPhotoDelivery
            let hdrFormat = mode == .hdr && !deferred ? cameraManager.directHDRCaptureFormat : nil
            let plan = PhotoCapturePlan.resolve(mode: mode, deferredDelivery: deferred, directHDRAvailable: hdrFormat != nil)
            return CameraCaptureSelection(source: source, lutKey: prepared.key, lut: prepared.lut, profile: prepared.profile,
                adjustment: prepared.adjustment, plan: plan, curve: curveLibrary.selectedCurveDefinition, curveFields: curveDiagnosticFields(selectedCurve),
                colorFields: colorAdjustmentDiagnosticFields, lutIntensity: CameraCapturePolicy.defaultLUTIntensity,
                hdrFormat: hdrFormat, filmResource: prepared.resource)
        }
        await coordinator.capture(selection: selection, currentLookKey: { previewLUTKey },
            onAccepted: {
                shutterPressed = true
                cameraManager.hapticMedium.impactOccurred()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(100))
                    shutterPressed = false
                }
            }, onWillCapture: { id, startedAt in
                guard shutterAnimationEnabled, !isReviewingPhotos else { return }
                var exposure = ShutterExposure(id: id, startedAt: startedAt, waitsForLivePreview: !reduceMotion)
                if !reduceMotion, CACurrentMediaTime() - startedAt <= ShutterExposure.lateMountThreshold {
                    let previous = capturePipeline.lastPreview.map {
                        RecentPhotoThumbnail(id: $0.id, image: $0.image, captureDate: $0.captureDate, captureID: $0.id)
                    }
                    exposure.badgeSnapshot = previous ?? lastPhotoThumbnail ?? RecentPhotoThumbnail(id: id, image: nil)
                }
                shutterExposure = exposure
            }, onExposureComplete: { id, endedAt in
                if shutterExposure?.id == id { shutterExposure?.nativeExposureEndedAt = endedAt }
            })
    }

    private var controlOrientation: UIDeviceOrientation {
        screenshotPreview || cameraManager.usesDuoInnerDisplay ? .portrait : cameraManager.controlsOrientation
    }

    /// Compensate only for physical rotation that the window has not already applied.
    private var controlRotationAngle: Angle {
        switch controlOrientation {
        case .portraitUpsideDown: return .degrees(180)
        case .landscapeLeft: return .degrees(90)
        case .landscapeRight: return .degrees(-90)
        default: return .degrees(0)
        }
    }

    /// 视觉反馈：reticle 立刻在 location 弹出 + 轻触感。**不**触发 AVF 对焦——
    /// 真正的对焦/AE 提交延迟到手势意图明确后。仅点按时清零补偿。
    private func showFocusReticle(at location: CGPoint) {
        cameraManager.hapticLight.impactOccurred()
        focusPoint = location
        focusReticleRevision += 1
        showFocusIndicator = true
    }

    /// Map the visible point through the current preview rotation before focus/AE.
    private func commitFocusToDevice(at location: CGPoint, in size: CGSize, resetExposure: Bool = true) {
        let point = CameraOrientationPolicy.focusPoint(at: location, viewport: size, rotation: cameraManager.previewRotation)
        cameraManager.setFocusAndExposure(normalizedPoint: point, resetExposure: resetExposure)
    }

    /// 3.5s 后若 focus 已不再 locked（focusHoldTimer 已过期）则淡出 reticle。
    /// 检查 isFocusLocked 是为了让连续多次 tap 期间 reticle 始终可见——只在最后一次过期才消失。
    private func scheduleHideFocusReticle() {
        let revision = focusReticleRevision
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if focusReticleRevision == revision, !cameraManager.isFocusLocked {
                withAnimation(.easeOut(duration: 0.3)) {
                    showFocusIndicator = false
                }
            }
        }
    }

    /// 斜向移动或手势取消时，撤销这次触摸显示的 reticle。
    /// AVF 还没提交，所以无需 restore 任何相机状态。
    private func cancelFocusReticle() {
        withAnimation(.easeOut(duration: 0.18)) {
            showFocusIndicator = false
        }
    }

    /// Both axes work across the viewfinder in the orientation at touch-down.
    private func unifiedPreviewGesture(viewportSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($previewGestureActive) { _, active, _ in active = true }
            .onChanged { value in
                guard !coordinator.isShutterBusy else { return }
                updatePreviewGesture(value, viewportSize: viewportSize)
            }
            .onEnded { value in
                defer { resetPreviewGesture() }
                guard !coordinator.isShutterBusy else { return }
                updatePreviewGesture(value, viewportSize: viewportSize)
                if previewGestureRouting.shouldFocus {
                    focusPreview(at: value.startLocation, in: viewportSize)
                }
                cameraManager.diagnostics.event("preview_gesture_ended",
                    "intent=\(previewGestureRouting.intent) ev=\(cameraManager.exposureBias) temperature_bias=\(whiteBalanceCompensation.temperature)")
            }
    }

    private func updatePreviewGesture(_ value: DragGesture.Value, viewportSize: CGSize) {
        if dragStartLocation == nil {
            dragStartLocation = value.startLocation
            biasAtDragStart = cameraManager.exposureBias
            gestureOrientation = controlOrientation
            if !cameraManager.isFocusLocked {
                didShowReticleThisGesture = true
                showFocusReticle(at: value.startLocation)
            }
        }

        let movement = PreviewGestureRouting.axes(for: value.translation, orientation: gestureOrientation)
        let previousIntent = previewGestureRouting.intent
        let intent = previewGestureRouting.update(horizontal: movement.horizontal, vertical: movement.vertical)
        if previousIntent == .undecided, intent != .undecided {
            if !cameraManager.isFocusLocked, !didShowReticleThisGesture {
                didShowReticleThisGesture = true
                showFocusReticle(at: value.startLocation)
            }
            cameraManager.beginFocusAdjustment()
            if !cameraManager.isFocusLocked {
                commitFocusToDevice(at: value.startLocation, in: viewportSize, resetExposure: false)
            }
            cameraManager.hapticSoft.impactOccurred()
        }
        switch intent {
        case .exposure:
            cameraManager.setExposureBias(biasAtDragStart + Float(movement.vertical) / 100)
        case .temperature:
            updateTemperatureDrag(movement.horizontal)
        case .undecided:
            break
        }
    }

    private func updateTemperatureDrag(_ horizontal: CGFloat) {
        let previous = whiteBalanceCompensation.temperature
        let entered = temperatureDrag == nil
        let drag = temperatureDrag ?? TemperatureCompensationDrag(bias: previous)
        if entered { temperatureDrag = drag }
        var compensation = whiteBalanceCompensation
        compensation.setTemperature(drag.update(horizontal: horizontal))
        let current = compensation.temperature
        if current != previous { whiteBalanceCompensation = compensation }
        if !entered, current != previous, current == 0 || current * previous < 0 {
            cameraManager.hapticSoft.impactOccurred()
        }
    }

    private func focusPreview(at location: CGPoint, in viewportSize: CGSize) {
        guard !coordinator.isShutterBusy else { return }
        if !didShowReticleThisGesture { showFocusReticle(at: location) }
        whiteBalanceCompensation.setTemperature(0)
        commitFocusToDevice(at: location, in: viewportSize)
        scheduleHideFocusReticle()
    }

    private func resetPreviewGesture() {
        cameraManager.endFocusAdjustment()
        if previewGestureRouting.intent != .undecided { scheduleHideFocusReticle() }
        if dragStartLocation != nil, didShowReticleThisGesture, !cameraManager.isFocusLocked { cancelFocusReticle() }
        previewGestureRouting = PreviewGestureRouting()
        dragStartLocation = nil
        temperatureDrag = nil
        didShowReticleThisGesture = false
    }

    private func pickerCoverPresets(isVisible: Bool) -> [FilmPreset] {
        guard isVisible else { return [] }
        return allFilmSources.compactMap { source in
            if case .preset(let preset) = source { return preset }
            return nil
        }
    }

    private func preparePickerCovers(_ presets: [FilmPreset]) async {
        guard !presets.isEmpty else { return }
        preparedPickerCovers = preparedPickerCovers.filter { presets.contains($0.key) }
        let missing = presets.filter { preparedPickerCovers[$0] == nil }
        guard !missing.isEmpty else { return }
        do {
            let covers = try await FilmSourcePickerStrip.preloadCovers(presets: missing, displayScale: displayScale)
            try Task.checkCancellation()
            preparedPickerCovers.merge(covers) { _, new in new }
        } catch is CancellationError {
            return
        } catch {
            cameraManager.diagnostics.event("camera_picker_covers_failed", Diagnostics.errorFields(error))
        }
    }

    private var allFilmSources: [FilmSource] {
        filmSettings.preferences.cameraSources(
            FilmPagePreferences.catalogPresets.map(FilmSource.preset) + customLUTs.filter { !$0.isDeleted }.map(FilmSource.from),
            current: source)
    }

}
