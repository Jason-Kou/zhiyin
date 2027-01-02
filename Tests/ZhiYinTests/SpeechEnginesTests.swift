import XCTest
import AVFoundation
import Speech
@testable import ZhiYin

@MainActor
final class SpeechEnginesTests: XCTestCase {
    func testPreviewTimingIsPerRecording() async {
        var first = PreviewTiming(engine: .apple, started: 1)
        XCTAssertNil(first.firstPreviewMS)
        first.receivedText(at: 1.825)
        first.receivedText(at: 2.0)
        XCTAssertEqual(first.firstPreviewMS, 825)
        XCTAssertEqual(first.engine.previewInterval, 0.05)
        let next = PreviewTiming(engine: .funasr)
        XCTAssertNil(next.firstPreviewMS)
        XCTAssertEqual(next.engine.previewInterval, 0.2)
        XCTAssertEqual(SpeechEngine.whisper.previewInterval, 0.2)
    }

    func testPreferencesAndOlderSystems() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(SpeechEngines.savedEngine(defaults, supportsApple: true), .funasr)
        defaults.set("whisper", forKey: "sttEngine")
        defaults.set(true, forKey: "appleDictation")
        XCTAssertEqual(SpeechEngines.savedEngine(defaults, supportsApple: false), .whisper)
        XCTAssertEqual(SpeechEngines.savedEngine(defaults, supportsApple: true), .apple)
    }

    func testSwitchWaitsForReleaseAndPreservesLanguages() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Requires macOS 26") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("auto", forKey: "recognitionLanguage")
        defaults.set("en_US", forKey: "appleDictationLocale")
        let engines = SpeechEngines(defaults: defaults)
        var activations: [SpeechEngine] = []
        engines.onChange = { [weak engines] in
            if let engines { activations.append(engines.selected) }
        }
        engines.setBusy(true)
        engines.select(.apple)
        XCTAssertTrue(activations.isEmpty)
        XCTAssertEqual(SpeechEngines(defaults: defaults).selected, .funasr)
        engines.setBusy(false)
        XCTAssertEqual(activations, [.apple])
        XCTAssertEqual(SpeechEngines(defaults: defaults).selected, .apple)
        engines.select(.funasr)
        XCTAssertEqual(activations, [.apple, .funasr])
        XCTAssertEqual(engines.localeID, "en_US")
        XCTAssertEqual(defaults.string(forKey: "recognitionLanguage"), "auto")
        XCTAssertEqual(SpeechEngines(defaults: defaults).selected, .funasr)
    }

    // Optional integration test. Name a dictation locale this Mac lacks, such
    // as zh_CN. It is downloaded for real and stays installed. Needs en_US.
    func testMissingLanguageDownloadsAutomatically() async throws {
        guard #available(macOS 26, *),
              let missing = ProcessInfo.processInfo.environment["ZHIYIN_TEST_MISSING_LOCALE"] else {
            throw XCTSkip("Set ZHIYIN_TEST_MISSING_LOCALE for a real download")
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(missing, forKey: "appleDictationLocale")
        let engines = SpeechEngines(defaults: defaults)
        engines.onChange = { [weak engines] in engines?.prepareApple() }
        engines.select(.apple)
        for _ in 0..<1000 where !engines.appleStatus.hasPrefix("Downloading") { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(engines.appleStatus.hasPrefix("Downloading"), engines.appleStatus)
        XCTAssertFalse(engines.installed.contains(missing))

        engines.selectLocale("en_US")
        for _ in 0..<100 where engines.preparing { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(engines.ready, engines.status)
        let ready = engines.status
        try await Task.sleep(for: .seconds(3))
        XCTAssertEqual(engines.status, ready)

        engines.selectLocale(missing)
        for _ in 0..<3000 where engines.preparing { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(engines.ready, engines.status)
        XCTAssertTrue(engines.installed.contains(missing))
    }

    // Optional integration test. Supply a 16 kHz mono Mandarin WAV and run
    // with the local FunASR service and zh_CN dictation assets already present.
    func testLocalRoundTrip() async throws {
        guard #available(macOS 26, *),
              let path = ProcessInfo.processInfo.environment["ZHIYIN_TEST_WAV"] else {
            throw XCTSkip("Set ZHIYIN_TEST_WAV for on-device integration")
        }
        let url = URL(fileURLWithPath: path)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engines = SpeechEngines(defaults: defaults)
        engines.serverReady = await SenseVoiceTranscriber().isServerReady()
        let baseline = try await engines.replay(url)
        XCTAssertFalse(baseline.isEmpty)
        engines.select(.apple)
        engines.serverReady = false
        engines.prepareApple()
        for _ in 0..<100 where engines.preparing { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(engines.ready, engines.status)
        let replay = try await engines.replay(url)
        XCTAssertFalse(replay.isEmpty)

        let locale = Locale(identifier: engines.localeID)
        let cancelled = AppleDictation(locale: locale, vocabulary: []) { _ in }
        cancelled.cancel()
        var previews = [String]()
        let stream = AppleDictation(locale: locale, vocabulary: []) { previews.append($0) }
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 3200))
        while file.framePosition < file.length {
            try file.read(into: buffer)
            let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
            stream.append(Array(samples))
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTAssertFalse(previews.isEmpty)
        let live = try await stream.finish()
        XCTAssertEqual(live, replay)
        engines.select(.funasr)
        XCTAssertFalse(engines.ready)
        engines.serverReady = true
        let after = try await engines.replay(url)
        XCTAssertEqual(baseline, after)
    }
}
