import Foundation
import AVFoundation
import AudioToolbox
import LoudnessKit

// MARK: - Settings

public enum OutputFormat: String, CaseIterable, Identifiable, Codable, Sendable {
    case wav, flac, mp3
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .wav: return "WAV"
        case .flac: return "FLAC"
        case .mp3: return "MP3"
        }
    }
    public var fileExtension: String { rawValue }
    /// Bit depths the format can store (0 = not applicable).
    public var bitDepths: [Int] {
        switch self {
        case .wav: return [16, 24, 32]
        case .flac: return [16, 24]
        case .mp3: return []
        }
    }
}

public enum FadeCurve: String, CaseIterable, Identifiable, Codable, Sendable {
    case sCurve, linear, logarithmic
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .sCurve: return "S-curve"
        case .linear: return "Linear"
        case .logarithmic: return "Logarithmic"
        }
    }

    /// Gain for position t in 0…1 (0 = silent end of the fade, 1 = full level).
    public func gain(_ t: Double) -> Double {
        let x = min(max(t, 0), 1)
        switch self {
        case .linear: return x
        case .sCurve: return 0.5 - 0.5 * cos(Double.pi * x)
        case .logarithmic:
            // straight line in dB over 60 dB, blended to true silence at the very end
            if x <= 0 { return 0 }
            return pow(10, (x - 1) * 3) * min(1, x * 20)
        }
    }
}

public struct ExportSettings: Sendable, Equatable, Codable {
    public var format: OutputFormat = .wav
    /// 16 / 24 / 32 (32 = float, WAV only). Ignored for MP3.
    public var bitDepth: Int = 24
    /// nil = keep the source sample rate
    public var sampleRate: Double? = nil
    public var mp3Kbps: Int = 320
    /// MP3 variable bit rate (LAME -V); `mp3Kbps` is then ignored.
    public var mp3VBR: Bool = false
    /// LAME VBR quality 0 (best, ~245 kbps) … 9 (smallest, ~65 kbps)
    public var mp3VBRQuality: Int = 0
    public var fadeInMs: Double = 500
    public var fadeOutMs: Double = 1500
    public var fadeCurve: FadeCurve = .sCurve
    /// TPDF dither when writing 16-bit
    public var dither: Bool = true

    public init() {}
}

/// Loudness correction for one part.
public struct LoudnessCorrection: Sendable, Equatable {
    public var gainDB: Double = 0
    /// nil = no limiter
    public var limiterCeilingDB: Double? = nil
    /// Re-measure the written file and re-render (max 3 passes) until within 0.15 LU of this.
    public var matchTargetLUFS: Double? = nil
    /// Re-measure and re-render until the true peak is under this ceiling.
    public var enforceCeilingDB: Double? = nil

    public init(gainDB: Double = 0, limiterCeilingDB: Double? = nil,
                matchTargetLUFS: Double? = nil, enforceCeilingDB: Double? = nil) {
        self.gainDB = gainDB
        self.limiterCeilingDB = limiterCeilingDB
        self.matchTargetLUFS = matchTargetLUFS
        self.enforceCeilingDB = enforceCeilingDB
    }

    public static let none = LoudnessCorrection()
    public var isNone: Bool { gainDB == 0 && limiterCeilingDB == nil && matchTargetLUFS == nil && enforceCeilingDB == nil }
}

public struct PartExportJob: Sendable {
    public var source: URL
    public var startFrame: Int
    public var endFrame: Int
    public var destination: URL
    public var title: String
    public var settings: ExportSettings
    public var correction: LoudnessCorrection

    public init(source: URL, startFrame: Int, endFrame: Int, destination: URL, title: String,
                settings: ExportSettings, correction: LoudnessCorrection = .none) {
        self.source = source
        self.startFrame = startFrame
        self.endFrame = endFrame
        self.destination = destination
        self.title = title
        self.settings = settings
        self.correction = correction
    }
}

public struct PartExportOutcome: Sendable {
    public var destination: URL
    public var encoder: String
    public var passes: Int
    public var finalGainDB: Double
    public var limiterMaxReductionDB: Double
    public var measured: LoudnessResult?
}

public enum ExportError: LocalizedError {
    case noMP3Encoder
    case encoderFailed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case .noMP3Encoder:
            return "MP3 export needs LAME or ffmpeg (macOS has no built-in MP3 encoder). Install one with Homebrew:  brew install lame"
        case .encoderFailed(let s): return "Encoder failed: \(s)"
        case .unsupported(let s): return s
        }
    }
}

// MARK: - Exporter

public enum PartExporter {
    /// Safety margin under the requested ceiling for the limiter (interpolation tolerance).
    public static let limiterMargin = 0.15
    public static let mp3SampleRates: [Double] = [32_000, 44_100, 48_000]

    public static func externalTool(_ name: String) -> URL? {
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin"]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            dirs += path.split(separator: ":").map(String.init)
        }
        for d in dirs {
            let url = URL(fileURLWithPath: d).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// "LAME", "ffmpeg" or nil
    public static var mp3EncoderName: String? {
        if externalTool("lame") != nil { return "LAME" }
        if externalTool("ffmpeg") != nil { return "ffmpeg" }
        return nil
    }

    /// Output sample rate actually used for a format (MP3 is limited to 48 kHz).
    public static func effectiveSampleRate(_ settings: ExportSettings, sourceRate: Double) -> Double {
        let wanted = settings.sampleRate ?? sourceRate
        if settings.format == .mp3, wanted > 48_000 {
            return sourceRate.truncatingRemainder(dividingBy: 44_100) == 0 ? 44_100 : 48_000
        }
        return wanted
    }

    /// Renders the job; with `matchTargetLUFS` / `enforceCeilingDB` it measures the written file and
    /// re-renders with a corrected gain / limiter ceiling (up to 3 passes).
    /// - stage: short description of the current step (processing, encoding, measuring…)
    public static func run(_ job: PartExportJob, progress: ((Double) -> Void)? = nil,
                           isCancelled: (() -> Bool)? = nil,
                           stage: ((String) -> Void)? = nil) throws -> PartExportOutcome {
        var corr = job.correction
        var passes = 1
        var (encoder, reduction) = try renderOnce(job, corr, pass: passes, progress: progress, isCancelled: isCancelled, stage: stage)
        stage?("Measuring the written file")
        var measured = try? SourceAnalyzer.measure(url: job.destination)
        let wants = corr.matchTargetLUFS != nil || corr.enforceCeilingDB != nil
        while wants, passes < 3, let m = measured {
            if isCancelled?() == true { throw AudioFileAnalysisError.cancelled }
            var changed = false
            if let t = corr.matchTargetLUFS, let i = m.integrated, abs(i - t) > 0.15 {
                corr.gainDB += t - i
                changed = true
            }
            if let c = corr.enforceCeilingDB, m.truePeak > c + 0.05 {
                let excess = m.truePeak - c + 0.05
                if let lc = corr.limiterCeilingDB { corr.limiterCeilingDB = lc - excess } else { corr.gainDB -= excess }
                changed = true
            }
            guard changed else { break }
            passes += 1
            (encoder, reduction) = try renderOnce(job, corr, pass: passes, progress: progress, isCancelled: isCancelled, stage: stage)
            stage?("Measuring the written file (pass \(passes))")
            measured = try? SourceAnalyzer.measure(url: job.destination)
        }
        return PartExportOutcome(destination: job.destination, encoder: encoder, passes: passes,
                                 finalGainDB: corr.gainDB, limiterMaxReductionDB: reduction, measured: measured)
    }

    private static func renderOnce(_ job: PartExportJob, _ corr: LoudnessCorrection, pass: Int,
                                   progress: ((Double) -> Void)?, isCancelled: (() -> Bool)?,
                                   stage: ((String) -> Void)?) throws -> (String, Double) {
        let fm = FileManager.default
        let s = job.settings
        if s.format == .mp3, mp3EncoderName == nil { throw ExportError.noMP3Encoder }
        try? fm.removeItem(at: job.destination)
        try fm.createDirectory(at: job.destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        let source = try AVAudioFile(forReading: job.source)
        let srcFormat = source.processingFormat
        let channels = Int(srcFormat.channelCount)
        let outRate = effectiveSampleRate(s, sourceRate: srcFormat.sampleRate)
        // describe the processing step
        var steps: [String] = []
        if abs(corr.gainDB) > 0.005 { steps.append("gain \(Fmt.db(corr.gainDB, signed: true))") }
        if corr.limiterCeilingDB != nil { steps.append("true-peak limiter") }
        if s.fadeInMs > 0 || s.fadeOutMs > 0 { steps.append("fades") }
        if abs(outRate - srcFormat.sampleRate) > 0.5 { steps.append("resampling to \(Fmt.num(outRate / 1000, outRate.truncatingRemainder(dividingBy: 1000) == 0 ? 0 : 1)) kHz") }
        let passNote = pass > 1 ? " – correction pass \(pass)" : ""
        stage?((steps.isEmpty ? "Copying audio" : "Processing: " + steps.joined(separator: ", ")) + passNote)

        switch s.format {
        case .wav:
            let bits = [16, 24, 32].contains(s.bitDepth) ? s.bitDepth : 24
            let sink = try AVAudioFileSink(url: job.destination, settings: pcmSettings(bits: bits, rate: outRate, channels: channels))
            let r = try render(job, corr, source: source, outRate: outRate, sink: sink, ditherBits: bits == 16 && s.dither ? 16 : nil,
                               progress: progress, isCancelled: isCancelled)
            return ("Core Audio", r)
        case .flac:
            let bits = s.bitDepth == 16 ? 16 : 24
            do {
                let sink = try FLACSink(url: job.destination, sampleRate: outRate, channels: channels, bits: bits)
                let r = try render(job, corr, source: source, outRate: outRate, sink: sink, ditherBits: bits == 16 && s.dither ? 16 : nil,
                                   progress: progress, isCancelled: isCancelled)
                return ("Core Audio", r)
            } catch AudioFileAnalysisError.cancelled {
                throw AudioFileAnalysisError.cancelled
            } catch {
                // fallback: WAV + external encoder
                try? fm.removeItem(at: job.destination)
                let temp = fm.temporaryDirectory.appendingPathComponent("aiffsplitter-\(UUID().uuidString).wav")
                defer { try? fm.removeItem(at: temp) }
                source.framePosition = 0
                let sink = try AVAudioFileSink(url: temp, settings: pcmSettings(bits: bits, rate: outRate, channels: channels))
                let r = try render(job, corr, source: source, outRate: outRate, sink: sink, ditherBits: bits == 16 && s.dither ? 16 : nil,
                                   progress: progress, isCancelled: isCancelled)
                if let flac = externalTool("flac") {
                    stage?("Encoding FLAC (flac)")
                    try runTool(flac, ["--silent", "--best", "-f", "-o", job.destination.path, temp.path])
                    return ("flac", r)
                } else if let ff = externalTool("ffmpeg") {
                    stage?("Encoding FLAC (ffmpeg)")
                    try runTool(ff, ["-hide_banner", "-loglevel", "error", "-y", "-i", temp.path,
                                     "-c:a", "flac", "-compression_level", "8", job.destination.path])
                    return ("ffmpeg", r)
                }
                throw ExportError.unsupported("FLAC encoding failed (\(error.localizedDescription)) and no flac/ffmpeg was found.")
            }
        case .mp3:
            let temp = fm.temporaryDirectory.appendingPathComponent("aiffsplitter-\(UUID().uuidString).wav")
            defer { try? fm.removeItem(at: temp) }
            let sink = try AVAudioFileSink(url: temp, settings: pcmSettings(bits: 24, rate: outRate, channels: channels))
            let r = try render(job, corr, source: source, outRate: outRate, sink: sink, ditherBits: nil,
                               progress: progress, isCancelled: isCancelled)
            let kbps = String(s.mp3Kbps)
            let vq = String(min(9, max(0, s.mp3VBRQuality)))
            let mp3Desc = s.mp3VBR ? "VBR V\(vq)" : "\(kbps) kbps"
            if let lame = externalTool("lame") {
                stage?("Encoding MP3 \(mp3Desc) (LAME)")
                let rate = s.mp3VBR ? ["-V", vq] : ["-b", kbps, "--cbr"]
                try runTool(lame, ["--silent", "-q", "0"] + rate + ["--noreplaygain",
                                   "--tt", job.title, temp.path, job.destination.path])
                return ("LAME", r)
            } else if let ff = externalTool("ffmpeg") {
                stage?("Encoding MP3 \(mp3Desc) (ffmpeg)")
                try runTool(ff, ["-hide_banner", "-loglevel", "error", "-y", "-i", temp.path,
                                 "-c:a", "libmp3lame"] + (s.mp3VBR ? ["-q:a", vq] : ["-b:a", "\(kbps)k"]) + ["-metadata", "title=\(job.title)",
                                 job.destination.path])
                return ("ffmpeg", r)
            }
            throw ExportError.noMP3Encoder
        }
    }

    static func pcmSettings(bits: Int, rate: Double, channels: Int) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: rate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: bits,
            AVLinearPCMIsFloatKey: bits == 32,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func runTool(_ tool: URL, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = tool
        p.arguments = arguments
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        let data = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw ExportError.encoderFailed("\(tool.lastPathComponent): \(msg.suffix(400))")
        }
    }

    /// gain → limiter → fades (source rate) → optional high-quality resample → dither → sink.
    /// Returns the limiter's maximum gain reduction (dB).
    private static func render(_ job: PartExportJob, _ corr: LoudnessCorrection, source: AVAudioFile, outRate: Double,
                               sink: AudioSink, ditherBits: Int?,
                               progress: ((Double) -> Void)?, isCancelled: (() -> Bool)?) throws -> Double {
        defer { sink.close() }
        let srcFormat = source.processingFormat
        let channels = Int(srcFormat.channelCount)
        let processed = ProcessedPart(file: source, start: job.startFrame, end: job.endFrame,
                                      gainDB: corr.gainDB, limiterCeilingDB: corr.limiterCeilingDB.map { $0 - limiterMargin },
                                      settings: job.settings)
        let chunk: AVAudioFrameCount = 16_384
        var rng = XorShift(seed: 0x9E37_79B9_7F4A_7C15)
        let lsb = ditherBits.map { Float(1.0 / pow(2.0, Double($0 - 1))) }
        let total = Double(max(1, processed.frameCount))
        var lastReported = -1.0

        func report() {
            guard let progress else { return }
            let p = Double(processed.emitted) / total
            if p - lastReported >= 0.02 { lastReported = p; progress(min(0.98, p)) }
        }
        func write(_ buf: AVAudioPCMBuffer) throws {
            if let lsb, let d = buf.floatChannelData {
                for c in 0..<channels {
                    for i in 0..<Int(buf.frameLength) { d[c][i] += (rng.nextUnit() - rng.nextUnit()) * lsb }
                }
            }
            try sink.write(buf)
        }

        if abs(outRate - srcFormat.sampleRate) < 0.5 {
            guard let buf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunk) else {
                throw AudioFileAnalysisError.cannotAllocateBuffer
            }
            while true {
                if isCancelled?() == true { throw AudioFileAnalysisError.cancelled }
                let n = try processed.next(into: buf, maxFrames: Int(chunk))
                if n == 0 { break }
                try write(buf)
                report()
            }
        } else {
            guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outRate,
                                                channels: srcFormat.channelCount, interleaved: false),
                  let converter = AVAudioConverter(from: srcFormat, to: outFormat),
                  let inBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunk),
                  let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: chunk) else {
                throw ExportError.unsupported("Cannot resample to \(Int(outRate)) Hz.")
            }
            converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            var readError: Error?
            var finished = false
            while true {
                if isCancelled?() == true { throw AudioFileAnalysisError.cancelled }
                outBuf.frameLength = 0
                var convError: NSError?
                let status = converter.convert(to: outBuf, error: &convError) { packets, inStatus in
                    if finished { inStatus.pointee = .endOfStream; return nil }
                    do {
                        let n = try processed.next(into: inBuf, maxFrames: min(Int(packets), Int(chunk)))
                        if n == 0 { finished = true; inStatus.pointee = .endOfStream; return nil }
                        inStatus.pointee = .haveData
                        return inBuf
                    } catch {
                        readError = error
                        finished = true
                        inStatus.pointee = .endOfStream
                        return nil
                    }
                }
                if let readError { throw readError }
                if status == .error { throw convError ?? ExportError.unsupported("Resampling failed.") }
                if outBuf.frameLength > 0 { try write(outBuf) }
                report()
                if status == .endOfStream || (status == .inputRanDry && outBuf.frameLength == 0) { break }
            }
        }
        progress?(0.99)
        return processed.limiterReductionDB
    }
}

/// Produces the processed audio of one part at the source rate: gain, true-peak limiter, fades.
/// Also used for playback preview ("as exported").
public final class ProcessedPart {
    public let frameCount: Int
    public private(set) var emitted = 0
    private let file: AVAudioFile
    private let start: Int
    private let channels: Int
    private let gain: Float
    private let limiter: TruePeakLimiter?
    private var skip: Int
    private var flushLeft: Int
    private var read = 0
    private let fadeIn: Int
    private let fadeOut: Int
    private let curve: FadeCurve
    private let inBuf: AVAudioPCMBuffer
    private let chunk = 16_384
    private var pending: [[Float]]
    private var pendingCount = 0
    private var pendingOffset = 0
    private var scratch: [UnsafeMutablePointer<Float>]

    /// Preview of a part as it will be exported, starting `beginAt` frames into the part.
    public convenience init(url: URL, startFrame: Int, endFrame: Int, beginAt: Int, settings: ExportSettings,
                            correction: LoudnessCorrection) throws {
        let f = try AVAudioFile(forReading: url)
        self.init(file: f, start: startFrame, end: endFrame, gainDB: correction.gainDB,
                  limiterCeilingDB: correction.limiterCeilingDB.map { $0 - PartExporter.limiterMargin },
                  settings: settings, beginAt: beginAt)
    }

    init(file: AVAudioFile, start: Int, end: Int, gainDB: Double, limiterCeilingDB: Double?, settings: ExportSettings,
         beginAt: Int = 0) {
        self.file = file
        self.start = start
        let length = file.length
        let clampedEnd = min(end, Int(length))
        frameCount = max(0, clampedEnd - start)
        channels = Int(file.processingFormat.channelCount)
        gain = Float(pow(10.0, gainDB / 20.0))
        let sr = file.processingFormat.sampleRate
        limiter = limiterCeilingDB.map { TruePeakLimiter(sampleRate: sr, channels: Int(file.processingFormat.channelCount), ceilingDB: $0) }
        skip = limiter?.latency ?? 0
        flushLeft = limiter?.latency ?? 0
        var fi = Int((settings.fadeInMs / 1000 * sr).rounded())
        var fo = Int((settings.fadeOutMs / 1000 * sr).rounded())
        fi = max(0, fi); fo = max(0, fo)
        if fi + fo > frameCount, fi + fo > 0 {
            let scale = Double(frameCount) / Double(fi + fo)
            fi = Int(Double(fi) * scale); fo = Int(Double(fo) * scale)
        }
        fadeIn = fi
        fadeOut = fo
        curve = settings.fadeCurve
        inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(chunk))!
        pending = Array(repeating: [Float](repeating: 0, count: chunk), count: channels)
        scratch = (0..<channels).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: 16_384) }
        let b = min(max(0, beginAt), frameCount)
        emitted = b
        read = b
        file.framePosition = AVAudioFramePosition(start + b)
    }

    deinit { scratch.forEach { $0.deallocate() } }

    public var format: AVAudioFormat { file.processingFormat }

    var limiterReductionDB: Double { limiter?.maxReductionDB ?? 0 }

    /// Copies up to `maxFrames` processed frames into `out` (sets frameLength). Returns 0 at the end.
    public func next(into out: AVAudioPCMBuffer, maxFrames: Int) throws -> Int {
        if pendingOffset >= pendingCount {
            try refill()
            if pendingCount == 0 { out.frameLength = 0; return 0 }
        }
        let n = min(maxFrames, pendingCount - pendingOffset, Int(out.frameCapacity))
        guard let d = out.floatChannelData else { return 0 }
        for c in 0..<channels {
            pending[c].withUnsafeBufferPointer { src in
                d[c].update(from: src.baseAddress! + pendingOffset, count: n)
            }
        }
        pendingOffset += n
        out.frameLength = AVAudioFrameCount(n)
        return n
    }

    private func refill() throws {
        pendingCount = 0
        pendingOffset = 0
        while pendingCount == 0 {
            guard emitted < frameCount else { return }
            // 1. input: source audio, then zeros to flush the limiter look-ahead
            var n = 0
            if read < frameCount {
                let want = min(chunk, frameCount - read)
                try file.read(into: inBuf, frameCount: AVAudioFrameCount(want))
                n = Int(inBuf.frameLength)
                if n == 0 {   // file shorter than expected
                    read = frameCount
                    continue
                }
                read += n
            } else if flushLeft > 0 {
                n = min(chunk, flushLeft)
                for c in 0..<channels { inBuf.floatChannelData![c].update(repeating: 0, count: n) }
                inBuf.frameLength = AVAudioFrameCount(n)
                flushLeft -= n
            } else {
                return
            }
            guard let data = inBuf.floatChannelData else { throw AudioFileAnalysisError.noChannelData }
            if gain != 1 {
                for c in 0..<channels { for i in 0..<n { data[c][i] *= gain } }
            }
            // 2. limiter (output delayed by its latency)
            var src: [UnsafeMutablePointer<Float>] = (0..<channels).map { data[$0] }
            var from = 0
            if let limiter {
                limiter.process((0..<channels).map { UnsafePointer(data[$0]) }, scratch, frameCount: n)
                src = scratch
                from = min(skip, n)
                skip -= from
            }
            let count = min(n - from, frameCount - emitted)
            guard count > 0 else { continue }
            // 3. fades, indexed by output position within the part
            for c in 0..<channels {
                let s = src[c] + from
                pending[c].withUnsafeMutableBufferPointer { dst in
                    for i in 0..<count {
                        let pos = emitted + i
                        var g = 1.0
                        if pos < fadeIn { g *= curve.gain(Double(pos) / Double(fadeIn)) }
                        let fromEnd = frameCount - 1 - pos
                        if fromEnd < fadeOut { g *= curve.gain(Double(fromEnd) / Double(fadeOut)) }
                        dst[i] = g == 1 ? s[i] : Float(Double(s[i]) * g)
                    }
                }
            }
            pendingCount = count
            emitted += count
        }
    }
}

/// Small fast PRNG for TPDF dither.
struct XorShift {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 0x1234_5678 : seed }
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
    mutating func nextUnit() -> Float { Float(next() >> 40) / Float(1 << 24) }
}

// MARK: - Writers

protocol AudioSink: AnyObject {
    func write(_ buffer: AVAudioPCMBuffer) throws
    func close()
}

final class AVAudioFileSink: AudioSink {
    private var file: AVAudioFile?
    init(url: URL, settings: [String: Any]) throws {
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }
    func write(_ buffer: AVAudioPCMBuffer) throws { try file?.write(from: buffer) }
    func close() { file = nil }
}

/// FLAC via ExtAudioFile, so the bit depth (16 / 24) is stored correctly.
final class FLACSink: AudioSink {
    private var ref: ExtAudioFileRef?

    init(url: URL, sampleRate: Double, channels: Int, bits: Int) throws {
        var asbd = AudioStreamBasicDescription()
        asbd.mSampleRate = sampleRate
        asbd.mFormatID = kAudioFormatFLAC
        asbd.mFormatFlags = bits == 16 ? 1 : 3
        asbd.mChannelsPerFrame = UInt32(channels)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        _ = AudioFormatGetProperty(kAudioFormatProperty_FormatInfo, 0, nil, &size, &asbd)
        var created: ExtAudioFileRef?
        var status = ExtAudioFileCreateWithURL(url as CFURL, kAudioFileFLACType, &asbd, nil,
                                               AudioFileFlags.eraseFile.rawValue, &created)
        guard status == noErr, let created else {
            throw ExportError.unsupported("FLAC writer could not be created (\(status)).")
        }
        var client = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        status = ExtAudioFileSetProperty(created, kExtAudioFileProperty_ClientDataFormat,
                                         UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client)
        guard status == noErr else {
            ExtAudioFileDispose(created)
            throw ExportError.unsupported("FLAC writer rejected the client format (\(status)).")
        }
        ref = created
    }

    func write(_ buffer: AVAudioPCMBuffer) throws {
        guard let ref else { return }
        let status = ExtAudioFileWrite(ref, buffer.frameLength, buffer.audioBufferList)
        guard status == noErr else { throw ExportError.unsupported("FLAC write failed (\(status)).") }
    }

    func close() {
        if let ref { ExtAudioFileDispose(ref) }
        ref = nil
    }

    deinit { close() }
}
