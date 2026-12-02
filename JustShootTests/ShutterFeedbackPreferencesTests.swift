import AVFAudio
import SwiftUI
import XCTest
@testable import JustShoot

final class ShutterFeedbackPreferencesTests: XCTestCase {
    func testDefaultsAndStoredSelectionsAreIndependent() throws {
        let domain = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let animation = AppStorage(wrappedValue: ShutterFeedbackPreferences.animationEnabledByDefault,
                                   ShutterFeedbackPreferences.animationKey, store: defaults)
        let sound = AppStorage(wrappedValue: ShutterSoundMode.automatic, ShutterFeedbackPreferences.soundKey, store: defaults)
        XCTAssertTrue(animation.wrappedValue)
        XCTAssertEqual(sound.wrappedValue, .automatic)
        animation.wrappedValue = false
        for mode in ShutterSoundMode.allCases {
            sound.wrappedValue = mode
            XCTAssertEqual(defaults.string(forKey: ShutterFeedbackPreferences.soundKey), mode.rawValue)
            XCTAssertFalse(defaults.bool(forKey: ShutterFeedbackPreferences.animationKey))
        }
    }

    func testShutterRoutingUsesTheSelectedOutputAndPreservesSilentMode() {
        typealias Playback = CameraShutterAudio.Playback
        XCTAssertEqual(Playback.resolve(mode: .automatic, externalOutput: true, ambient: true), .routedPlayer)
        XCTAssertEqual(Playback.resolve(mode: .automatic, externalOutput: true, ambient: false), .silent)
        for ambient in [false, true] {
            XCTAssertEqual(Playback.resolve(mode: .automatic, externalOutput: false, ambient: ambient), .systemSound)
            for external in [false, true] {
                XCTAssertEqual(Playback.resolve(mode: .on, externalOutput: external, ambient: ambient), .routedPlayer)
                XCTAssertEqual(Playback.resolve(mode: .off, externalOutput: external, ambient: ambient), .silent)
            }
        }
    }

    func testSoundRoutesPreserveTheSystemFallbackAndReleasePlayback() async {
        await onCameraHardwareQueue {
            let audio = CameraShutterAudio()
            let session = AVAudioSession.sharedInstance()
            let original = session.category
            audio.configure(recording: false, supportsCustomSound: false)
            for mode in ShutterSoundMode.allCases {
                audio.setMode(mode)
                XCTAssertFalse(audio.canSuppressNativeSound(for: mode, supported: false))
            }
            audio.configure(recording: false, supportsCustomSound: true)
            audio.setMode(.automatic)
            XCTAssertTrue(audio.canSuppressNativeSound(for: .automatic, supported: true))
            XCTAssertEqual(session.category, .ambient)
            XCTAssertEqual(audio.play(.automatic), audio.playback)
            audio.setMode(.on)
            XCTAssertTrue(audio.canSuppressNativeSound(for: .on, supported: true))
            XCTAssertEqual(session.category, .playback)
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertEqual(audio.play(.on), .routedPlayer)
            audio.setMode(.off)
            XCTAssertTrue(audio.canSuppressNativeSound(for: .off, supported: true))
            XCTAssertFalse(audio.canSuppressNativeSound(for: .on, supported: true))
            XCTAssertNil(audio.play(.on))
            XCTAssertEqual(audio.play(.off), .silent)
            XCTAssertEqual(session.category, .ambient)
            audio.stop()
            XCTAssertEqual(session.category, original)
            XCTAssertFalse(audio.canSuppressNativeSound(for: .automatic, supported: true))
        }
    }

    func testSoundPreferenceChangesKeepTheLivePhotoRecordingSession() async {
        await onCameraHardwareQueue {
            let session = AVAudioSession.sharedInstance()
            let originalCategory = session.category
            let originalFeedback = session.allowHapticsAndSystemSoundsDuringRecording
            let audio = CameraShutterAudio()
            audio.configure(recording: true, supportsCustomSound: true)
            for mode in ShutterSoundMode.allCases {
                audio.setMode(mode)
                XCTAssertTrue(audio.canSuppressNativeSound(for: mode, supported: true))
                XCTAssertEqual(session.category, .playAndRecord)
                XCTAssertEqual(session.mode, .default)
                XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
                XCTAssertFalse(session.categoryOptions.contains(.duckOthers))
                XCTAssertFalse(session.categoryOptions.contains(.interruptSpokenAudioAndMixWithOthers))
                XCTAssertTrue(session.categoryOptions.contains(.allowBluetoothA2DP))
            }
            audio.stop()
            XCTAssertEqual(session.category, originalCategory)
            XCTAssertEqual(session.allowHapticsAndSystemSoundsDuringRecording, originalFeedback)
        }
    }

    func testAutomaticFeedbackAcrossWindowsPreservesSilentModeAndTheMicrophone() async {
        await onCameraHardwareQueue {
            let session = AVAudioSession.sharedInstance()
            let original = session.category
            let camera = CameraShutterAudio()
            let secondCamera = CameraShutterAudio()
            secondCamera.configure(recording: false, supportsCustomSound: true)
            XCTAssertEqual(session.category, .ambient)
            camera.setMode(.on)
            camera.configure(recording: true, supportsCustomSound: true)
            XCTAssertEqual(session.category, .playAndRecord)
            XCTAssertTrue(session.allowHapticsAndSystemSoundsDuringRecording)
            XCTAssertTrue(secondCamera.canSuppressNativeSound(for: .automatic, supported: true))
            XCTAssertEqual(secondCamera.play(.automatic), secondCamera.playback)
            secondCamera.setMode(.on)
            XCTAssertEqual(secondCamera.play(.on), .routedPlayer)
            XCTAssertEqual(session.category, .playAndRecord)
            camera.stop()
            XCTAssertEqual(session.category, .playback)
            secondCamera.setMode(.automatic)
            XCTAssertEqual(session.category, .ambient)
            XCTAssertEqual(secondCamera.play(.automatic), secondCamera.playback)
            secondCamera.stop()
            XCTAssertEqual(session.category, original)
        }
    }

    func testSwitchingBetweenStillsAndLivePhotosKeepsTheShutterMixable() async {
        let audio = CameraShutterAudio()
        let session = AVAudioSession.sharedInstance()
        let otherAudioWasPlaying = session.isOtherAudioPlaying
        for recording in [false, true, false] {
            await onCameraHardwareQueue {
                audio.configure(recording: recording, supportsCustomSound: true)
            }
            for mode in ShutterSoundMode.allCases {
                await onCameraHardwareQueue {
                    audio.setMode(mode)
                    XCTAssertTrue(audio.canSuppressNativeSound(for: mode, supported: true))
                    XCTAssertTrue(session.category == .ambient || session.categoryOptions.contains(.mixWithOthers))
                    XCTAssertFalse(session.categoryOptions.contains(.duckOthers))
                    XCTAssertFalse(session.categoryOptions.contains(.interruptSpokenAudioAndMixWithOthers))
                    XCTAssertEqual(audio.play(mode), audio.playback)
                }
                // Allow the complete 175 ms sample to play before changing the session category.
                try? await Task.sleep(for: .milliseconds(220))
                if otherAudioWasPlaying { XCTAssertTrue(session.isOtherAudioPlaying) }
            }
        }
        await onCameraHardwareQueue { audio.stop() }
        if otherAudioWasPlaying { XCTAssertTrue(session.isOtherAudioPlaying) }
    }

    // Camera teardown restores the process-wide audio session asynchronously on this queue.
    private func onCameraHardwareQueue(_ check: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in
            CameraManager.hardwareQueue.async {
                check()
                continuation.resume()
            }
        }
    }

    func testShutterUsesTheStandardM240InspiredMaster() throws {
        let url = try XCTUnwrap(CameraShutterAudio.sampleURL)
        let data = try Data(contentsOf: url)
        XCTAssertNotNil(data.range(of: Data("Original procedural sound design inspired by the Leica M (Typ 240)".utf8)))
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
        XCTAssertEqual(file.processingFormat.channelCount, 1)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                     frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        let samples = UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))
        let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
        XCTAssertEqual(10 * log10(energy / Double(samples.count)), -13.3, accuracy: 0.1)
        let peak = try XCTUnwrap(samples.map(abs).max())
        XCTAssertEqual(20 * log10(Double(peak)), -3.86, accuracy: 0.1)
    }

    func testShutterContactAndMechanicalReturnFinishDuringBladeClosure() throws {
        let file = try AVAudioFile(forReading: XCTUnwrap(CameraShutterAudio.sampleURL))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                     frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?.pointee)
        let rate = file.processingFormat.sampleRate
        let frames = UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
        func peak(_ seconds: Range<TimeInterval>) -> Float {
            let range = (Int(seconds.lowerBound * rate)..<Int(seconds.upperBound * rate)).clamped(to: frames.indices)
            return frames[range].map { abs($0) }.max() ?? 0
        }
        let duration = Double(frames.count) / rate
        XCTAssertLessThanOrEqual(duration, ShutterIrisTiming.closing)
        XCTAssertGreaterThan(duration, 0.14)
        XCTAssertGreaterThan(peak(0..<0.005), 0.10)
        let contact = peak(0.010..<0.030)
        let mechanicalReturn = peak(0.070..<0.130)
        XCTAssertGreaterThan(contact, 0.55)
        XCTAssertGreaterThan(mechanicalReturn, contact * 0.40)
        XCTAssertLessThan(mechanicalReturn, contact * 0.85)
        func meanSquare(_ seconds: Range<TimeInterval>) -> Double {
            let range = (Int(seconds.lowerBound * rate)..<Int(seconds.upperBound * rate)).clamped(to: frames.indices)
            return frames[range].reduce(0) { $0 + Double($1) * Double($1) } / Double(range.count)
        }
        // The two mechanical contacts should be separated by a distinctly quieter interval.
        XCTAssertLessThan(meanSquare(0.045..<0.065), meanSquare(0.070..<0.130) / 4)
        XCTAssertLessThan(peak((duration - 0.012)..<duration), 0.01)
    }
}
