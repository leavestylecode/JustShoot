import AppIntents
import AVFoundation
import CoreLocation
import LockedCameraCapture
import SwiftData
import SwiftUI
import XCTest
@testable import JustShoot

@MainActor
final class CameraControlLaunchTests: XCTestCase {
    func testIntentWaitsForNavigationAndRepeatedRequestsCoalesce() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("Camera Control requires iOS 18") }
        let request = CameraLaunchRequest.shared
        _ = request.consume()
        _ = try await OpenCameraIntent().perform()
        _ = try await OpenCameraIntent().perform()
        XCTAssertTrue(request.pending)
        XCTAssertTrue(request.consume())
        XCTAssertFalse(request.consume())
    }

    func testLockedCameraContinuationIsRegisteredAndOpensOnlyForCameraActivity() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("Locked capture requires iOS 18") }
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "NSUserActivityTypes") as? [String])
        XCTAssertTrue(types.contains(NSUserActivityTypeLockedCameraCapture))
        let scene = try await TestWindowScene.foreground()
        let delegate = AppVisualSceneDelegate()
        let request = CameraLaunchRequest.shared
        _ = request.consume()
        delegate.scene(scene, continue: NSUserActivity(activityType: "unrelated"))
        XCTAssertFalse(request.pending)
        delegate.scene(scene, continue: NSUserActivity(activityType: NSUserActivityTypeLockedCameraCapture))
        XCTAssertTrue(request.consume())
    }

    func testLaunchUsesAvailableLastFilmThenFirstVisibleFilmThenDefault() {
        let custom = FilmSource.custom(id: UUID(), displayName: "Test", iso: 200, fileName: "test.cube")
        let first = FilmSource.preset(.kodakGold200)
        XCTAssertEqual(CameraLaunchRequest.film(lastID: custom.id, visible: [first, custom]), custom)
        XCTAssertEqual(CameraLaunchRequest.film(lastID: custom.id, visible: [first]), first)
        XCTAssertEqual(CameraLaunchRequest.film(lastID: nil, visible: []), .preset(.kodakPortra400))
    }

    func testColdLaunchOpensCameraAndSecondIntentKeepsItsViewfinder() async throws {
        guard #available(iOS 18, *) else { throw XCTSkip("Camera Control requires iOS 18") }
        // A system permission prompt would take focus from subsequent hosted UI tests.
        let cameraAccess = AVCaptureDevice.authorizationStatus(for: .video)
        guard cameraAccess != .notDetermined,
              cameraAccess != .authorized || CLLocationManager().authorizationStatus != .notDetermined else {
            throw XCTSkip("Set camera and location permissions before testing the real viewfinder")
        }
        let container = try makeContainer()
        let request = CameraLaunchRequest.shared
        _ = try await OpenCameraIntent().perform()
        let previousFilmID = UserDefaults.standard.string(forKey: CameraLaunchRequest.lastFilmKey)
        let host = UIHostingController(rootView: Color.clear.modifier(CameraLaunchHost(isReady: true))
            .environmentObject(FilmCurveLibrary()).environment(MembershipStore()).modelContainer(container))
        let scene = try await TestWindowScene.foreground()
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKey()
            _ = request.consume()
            UserDefaults.standard.set(previousFilmID, forKey: CameraLaunchRequest.lastFilmKey)
        }
        let deadline = ContinuousClock.now + .seconds(6)
        while viewfinder(in: host) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let camera = try XCTUnwrap(viewfinder(in: host))
        XCTAssertFalse(request.pending)
        _ = try await OpenCameraIntent().perform()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(camera === viewfinder(in: host))
        XCTAssertFalse(request.pending)
    }

    private func viewfinder(in controller: UIViewController) -> CameraNavigationGestureBlocker.Controller? {
        if let camera = controller as? CameraNavigationGestureBlocker.Controller { return camera }
        return controller.children.lazy.compactMap { self.viewfinder(in: $0) }.first
    }

    func testLockedStillReplaysOnceAcrossJournalAndIndexHandoff() throws {
        let container = try makeContainer()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = CaptureJournal(root: root.appendingPathComponent("journal"))
        let date = Date(timeIntervalSince1970: 1_788_950_000)
        let timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 19_800))
        let photo = LockedCameraPhoto(presetID: FilmPreset.kodakGold200.id, capturedAt: date, timeZone: timeZone)
        let file = photo.url(in: root)
        XCTAssertEqual(LockedCameraPhoto(url: file), photo)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).jpegData(withCompressionQuality: 1) { _ in }
        try image.write(to: file)
        let job = try XCTUnwrap(journal.stageLockedPhoto(at: file, container: container))
        XCTAssertEqual(job.id, photo.id)
        XCTAssertEqual(job.recipe.filterName, photo.presetID)
        XCTAssertEqual(job.recipe.captureDate, date)
        XCTAssertNil(job.recipe.metadataFocalLength)
        XCTAssertEqual(try Data(contentsOf: journal.file("original.image", for: photo.id)), image)
        let replay = try XCTUnwrap(journal.stageLockedPhoto(at: file, container: container))
        XCTAssertEqual(replay.recipe.grainSeed, job.recipe.grainSeed)
        XCTAssertEqual(try journal.jobs().count, 1)

        let context = ModelContext(container)
        let saved = Photo(assetLocalIdentifier: nil, imageData: image, filmPresetName: photo.presetID)
        saved.id = photo.id
        context.insert(saved)
        try context.save()
        try FileManager.default.removeItem(at: journal.directory(for: photo.id))
        XCTAssertNil(try journal.stageLockedPhoto(at: file, container: container))
    }

    func testUnrecognizedLockedFileIsRetained() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("unknown.photo")
        try Data([1]).write(to: url)
        let journal = CaptureJournal(root: root.appendingPathComponent("journal"))
        let container = try makeContainer()
        XCTAssertThrowsError(try journal.stageLockedPhoto(at: url, container: container))
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(LockedCameraPhoto(presetID: nil).presetID, FilmPreset.kodakPortra400.id)
    }

    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(for: Photo.self, CustomLUT.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
    }
}
