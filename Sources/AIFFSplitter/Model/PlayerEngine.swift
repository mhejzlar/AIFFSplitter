import Foundation
import AVFoundation
import SplitterCore

/// File player that can play the whole file or a range (one part), with seeking.
@MainActor
final class PlayerEngine: ObservableObject {
    @Published private(set) var isPlaying = false
    @Published private(set) var position: Double = 0
    @Published private(set) var duration: Double = 0
    /// End of the range being played (nil = file end)
    @Published private(set) var stopAt: Double?
    @Published var lastError: String?
    /// Playing a part through the export processing (fades, loudness correction)
    @Published private(set) var isPreviewing = false

    typealias PreviewFactory = (_ offsetSeconds: Double) throws -> ProcessedPart
    private var preview: (start: Double, end: Double, factory: PreviewFactory)?
    private var previewSource: ProcessedPart?
    private var outstanding = 0
    private var exhausted = false

    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private var file: AVAudioFile?
    private var connectedFormat: AVAudioFormat?
    private var segmentStart: AVAudioFramePosition = 0
    private var token = 0
    private var timer: Timer?

    init() {
        engine.attach(node)
    }

    var hasFile: Bool { file != nil }

    func load(url: URL) {
        stopNode()
        do {
            let f = try AVAudioFile(forReading: url)
            let format = f.processingFormat
            let needsReconnect = connectedFormat.map {
                $0.sampleRate != format.sampleRate || $0.channelCount != format.channelCount
            } ?? true
            if needsReconnect {
                engine.stop()
                engine.disconnectNodeOutput(node)
                engine.connect(node, to: engine.mainMixerNode, format: format)
                connectedFormat = format
            }
            file = f
            duration = Double(f.length) / format.sampleRate
            position = 0
            stopAt = nil
            lastError = nil
        } catch {
            file = nil
            lastError = error.localizedDescription
        }
    }

    /// Plays part [start, end) from `from` through the export processing made by `factory`.
    func playPreview(start: Double, end: Double, from: Double, factory: @escaping PreviewFactory) {
        guard let f = file else { return }
        stopNode()
        let t = min(max(start, from), end)
        position = t
        stopAt = end
        preview = (start, end, factory)
        guard startEngine() else { return }
        do {
            previewSource = try factory(t - start)
        } catch {
            lastError = error.localizedDescription
            preview = nil
            return
        }
        segmentStart = AVAudioFramePosition(t * f.processingFormat.sampleRate)
        token += 1
        outstanding = 0
        exhausted = false
        feed(token)
        node.play()
        isPlaying = true
        isPreviewing = true
        startTimer()
    }

    private func feed(_ myToken: Int) {
        guard myToken == token, let src = previewSource else { return }
        while outstanding < 4 && !exhausted {
            guard let buf = AVAudioPCMBuffer(pcmFormat: src.format, frameCapacity: 16_384) else { exhausted = true; break }
            let n = (try? src.next(into: buf, maxFrames: 16_384)) ?? 0
            if n == 0 { exhausted = true; break }
            outstanding += 1
            node.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { _ in
                Task { @MainActor in
                    guard myToken == self.token else { return }
                    self.outstanding -= 1
                    self.feed(myToken)
                    if self.exhausted && self.outstanding == 0 { self.segmentFinished(myToken) }
                }
            }
        }
        if exhausted && outstanding == 0 { segmentFinished(myToken) }
    }

    /// Plays from `from` to `until` (nil = file end).
    func play(from: Double, until: Double? = nil) {
        guard file != nil else { return }
        stopNode()
        preview = nil
        position = min(max(0, from), duration)
        stopAt = until
        guard startEngine() else { return }
        schedule(from: position, until: until)
        node.play()
        isPlaying = true
        startTimer()
    }

    func toggle() {
        if isPlaying {
            pause()
        } else {
            let end = stopAt ?? duration
            if let p = preview {
                let from = position >= p.end - 0.05 || position < p.start ? p.start : position
                playPreview(start: p.start, end: p.end, from: from, factory: p.factory)
                return
            }
            let from = position >= end - 0.05 ? 0 : position
            play(from: from, until: stopAt.flatMap { $0 > from ? $0 : nil })
        }
    }

    func pause() {
        guard isPlaying else { return }
        let t = currentTime()
        stopNode()
        position = t
    }

    func seek(to seconds: Double) {
        guard file != nil else { return }
        let t = min(max(0, seconds), duration)
        if let p = preview {
            if t >= p.start && t < p.end {
                if isPlaying { playPreview(start: p.start, end: p.end, from: t, factory: p.factory) } else { position = t }
                return
            }
            preview = nil
            stopAt = nil
        }
        if let s = stopAt, t >= s { stopAt = nil }
        if isPlaying {
            play(from: t, until: stopAt)
        } else {
            position = t
        }
    }

    func stop() {
        stop(at: 0)
    }

    /// Stops and puts the playhead at `t`.
    func stop(at t: Double) {
        stopNode()
        preview = nil
        position = min(max(0, t), duration)
        stopAt = nil
    }

    func unload() {
        stopNode()
        preview = nil
        file = nil
        position = 0
        duration = 0
        stopAt = nil
    }

    // MARK: - Internals

    private func startEngine() -> Bool {
        do {
            if !engine.isRunning {
                engine.prepare()
                try engine.start()
            }
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private func schedule(from seconds: Double, until: Double?) {
        guard let f = file else { return }
        let sampleRate = f.processingFormat.sampleRate
        let start = AVAudioFramePosition(seconds * sampleRate)
        let end = min(f.length, until.map { AVAudioFramePosition($0 * sampleRate) } ?? f.length)
        let count = end - start
        guard count > 0 else { return }
        segmentStart = start
        token += 1
        let myToken = token
        node.scheduleSegment(f, startingFrame: start, frameCount: AVAudioFrameCount(count),
                             at: nil, completionCallbackType: .dataPlayedBack) { _ in
            Task { @MainActor in self.segmentFinished(myToken) }
        }
    }

    private func segmentFinished(_ finishedToken: Int) {
        guard finishedToken == token else { return }
        isPlaying = false
        isPreviewing = false
        stopTimer()
        position = stopAt ?? duration
    }

    private func stopNode() {
        token += 1
        node.stop()
        isPlaying = false
        isPreviewing = false
        previewSource = nil
        stopTimer()
    }

    private func currentTime() -> Double {
        guard let f = file,
              let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime) else { return position }
        let base = Double(segmentStart) / f.processingFormat.sampleRate
        let t = base + Double(playerTime.sampleTime) / playerTime.sampleRate
        return min(max(0, t), duration)
    }

    private func startTimer() {
        stopTimer()
        let t = Timer(timeInterval: 1.0 / 30.0, repeats: true) { _ in
            Task { @MainActor in self.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        guard isPlaying else { return }
        position = currentTime()
    }
}
