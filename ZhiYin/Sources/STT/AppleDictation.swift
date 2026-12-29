import AVFoundation
import Speech

/// A recording owns its analyzer, including while a new engine is being selected.
@MainActor
protocol DictationSession {
    func append(_ samples: [Float])
    func finish() async throws -> String
    func cancel()
}

@available(macOS 26, *)
@MainActor
final class AppleDictation: DictationSession {
    private let analyzer: SpeechAnalyzer
    private let input: AsyncStream<AnalyzerInput>.Continuation
    private let analysis: Task<String, Error>
    private let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                       channels: 1, interleaved: false)!
    private var failed = false

    init(locale: Locale, vocabulary: [String], preview: @escaping (String) -> Void) {
        let module = DictationTranscriber(locale: locale, preset: .progressiveLongDictation)
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        let (stream, continuation) = AsyncStream.makeStream(of: AnalyzerInput.self)
        input = continuation
        analysis = Task {
            let reader = Task {
                var confirmed = ""
                for try await result in module.results {
                    try Task.checkCancellation()
                    let segment = String(result.text.characters)
                    preview(confirmed + segment)
                    if result.isFinal { confirmed += segment }
                }
                return confirmed.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            do {
                if !vocabulary.isEmpty {
                    let context = AnalysisContext()
                    context.contextualStrings[.general] = vocabulary
                    try await analyzer.setContext(context)
                }
                try Task.checkCancellation()
                try await analyzer.start(inputSequence: stream)
                // This suspends until finish() closes the stream, including its last buffer.
                try await analyzer.finalizeAndFinishThroughEndOfInput()
                return try await reader.value
            } catch {
                reader.cancel()
                await analyzer.cancelAndFinishNow()
                throw error
            }
        }
    }

    func append(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(samples.count)),
              let pcm = buffer.int16ChannelData?[0] else { failed = true; return }
        buffer.frameLength = buffer.frameCapacity
        for i in samples.indices {
            pcm[i] = Int16(clamping: Int(samples[i] * 32768))
        }
        if case .terminated = input.yield(AnalyzerInput(buffer: buffer)) { failed = true }
    }

    func finish() async throws -> String {
        input.finish()
        let text = try await analysis.value
        if analysis.isCancelled { throw CancellationError() }
        if failed { throw CocoaError(.fileReadUnknown) }
        return text
    }

    func cancel() {
        input.finish()
        analysis.cancel()
        Task { [analyzer] in await analyzer.cancelAndFinishNow() }
    }

    /// ZhiYin records 16 kHz mono WAVs. Replay through the same path as the mic.
    static func replay(_ url: URL, locale: Locale, vocabulary: [String]) async throws -> String {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate == 16_000, format.channelCount == 1,
              let block = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let channel = block.floatChannelData?[0] else { throw CocoaError(.fileReadCorruptFile) }
        let session = AppleDictation(locale: locale, vocabulary: vocabulary) { _ in }
        do {
            while file.framePosition < file.length {
                try Task.checkCancellation()
                try file.read(into: block)
                guard block.frameLength > 0 else { break }
                session.append(Array(UnsafeBufferPointer(start: channel, count: Int(block.frameLength))))
                await Task.yield()
            }
            return try await session.finish()
        } catch {
            session.cancel()
            throw error
        }
    }
}
