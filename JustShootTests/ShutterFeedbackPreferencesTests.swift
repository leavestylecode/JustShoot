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
        let level = AppStorage(wrappedValue: ShutterSoundLevel.standard, ShutterFeedbackPreferences.levelKey, store: defaults)
        XCTAssertEqual(level.wrappedValue, .standard)
        XCTAssertTrue(animation.wrappedValue)
        XCTAssertEqual(sound.wrappedValue, .automatic)
        animation.wrappedValue = false
        level.wrappedValue = .soft
        for mode in ShutterSoundMode.allCases {
            sound.wrappedValue = mode
            XCTAssertEqual(defaults.string(forKey: ShutterFeedbackPreferences.soundKey), mode.rawValue)
            XCTAssertFalse(defaults.bool(forKey: ShutterFeedbackPreferences.animationKey))
            XCTAssertEqual(defaults.string(forKey: ShutterFeedbackPreferences.levelKey), ShutterSoundLevel.soft.rawValue)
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
            XCTAssertTrue(audio.play(.automatic))
            audio.setMode(.on)
            XCTAssertTrue(audio.canSuppressNativeSound(for: .on, supported: true))
            XCTAssertEqual(session.category, .playback)
            XCTAssertTrue(session.categoryOptions.contains(.mixWithOthers))
            XCTAssertTrue(audio.play(.on))
            audio.setMode(.off)
            XCTAssertTrue(audio.canSuppressNativeSound(for: .off, supported: true))
            XCTAssertFalse(audio.canSuppressNativeSound(for: .on, supported: true))
            XCTAssertFalse(audio.play(.on))
            XCTAssertFalse(audio.play(.off))
            XCTAssertEqual(session.category, original)
            audio.stop()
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
                for level in ShutterSoundLevel.allCases {
                    audio.setMode(mode, level: level)
                    XCTAssertTrue(audio.canSuppressNativeSound(for: mode, supported: true))
                    XCTAssertEqual(session.category, .playAndRecord)
                    XCTAssertEqual(session.mode, .videoRecording)
                }
            }
            audio.stop()
            XCTAssertEqual(session.category, originalCategory)
            XCTAssertEqual(session.allowHapticsAndSystemSoundsDuringRecording, originalFeedback)
        }
    }

    func testCameraWindowsShareMediaVolumeWithoutDisplacingTheMicrophone() async {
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
            XCTAssertTrue(secondCamera.play(.automatic))
            secondCamera.setMode(.on, level: .loud)
            XCTAssertTrue(secondCamera.play(.on))
            XCTAssertEqual(session.category, .playAndRecord)
            camera.stop()
            XCTAssertEqual(session.category, .playback)
            secondCamera.setMode(.automatic)
            XCTAssertEqual(session.category, .ambient)
            XCTAssertTrue(secondCamera.play(.automatic))
            secondCamera.stop()
            XCTAssertEqual(session.category, original)
        }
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

    func testAllLevelsUseTheOriginalM240InspiredMasterWithDistinctLoudnessAndHeadroom() throws {
        func samples(_ level: ShutterSoundLevel) throws -> [Float] {
            let url = try XCTUnwrap(level.sampleURL)
            let data = try Data(contentsOf: url)
            XCTAssertNotNil(data.range(of: Data("Original procedural sound design inspired by the Leica M (Typ 240)".utf8)))
            let file = try AVAudioFile(forReading: url)
            XCTAssertEqual(file.processingFormat.sampleRate, 48_000)
            XCTAssertEqual(file.processingFormat.channelCount, 1)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                         frameCapacity: AVAudioFrameCount(file.length)))
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        let soft = try samples(.soft)
        let standard = try samples(.standard)
        let loud = try samples(.loud)
        XCTAssertEqual(standard.count, soft.count)
        XCTAssertEqual(loud.count, soft.count)

        func rmsDB(_ samples: [Float]) -> Double {
            let energy = samples.reduce(0.0) { $0 + Double($1) * Double($1) }
            return 10 * log10(energy / Double(samples.count))
        }
        XCTAssertEqual(rmsDB(standard) - rmsDB(soft), 4, accuracy: 0.1)
        XCTAssertEqual(rmsDB(loud) - rmsDB(standard), 3, accuracy: 0.1)
        XCTAssertEqual(rmsDB(standard), -13.3, accuracy: 0.3)
        XCTAssertLessThan(try XCTUnwrap(loud.map(abs).max()), 0.92)

        // A level change must preserve the attack, return timing and timbre.
        for (clip, gainDB) in [(soft, Float(-4)), (loud, Float(3))] {
            let gain = pow(Float(10), gainDB / 20)
            let error = zip(clip, standard).map { abs($0 - $1 * gain) }.max()
            XCTAssertLessThan(try XCTUnwrap(error), 2 / 32768)
        }
    }

    func testShutterContactAndMechanicalReturnFinishDuringBladeClosure() throws {
        let url = try XCTUnwrap(ShutterSoundLevel.standard.sampleURL)
        let file = try AVAudioFile(forReading: url)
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
