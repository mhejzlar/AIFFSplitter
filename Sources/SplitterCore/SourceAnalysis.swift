import Foundation
import AVFoundation
import LoudnessKit

/// Min / max envelope of the file for drawing the waveform. One bucket per `bucketFrames` frames,
/// values are the min and max over all channels.
public struct WaveformEnvelope: Sendable {
    public var bucketFrames: Int
    public var sampleRate: Double
    public var minValues: [Float]
    public var maxValues: [Float]
    /// Per-bucket RMS (all channels), for a softer inner shape.
    public var rmsValues: [Float]

    public var bucketDuration: Double { Double(bucketFrames) / sampleRate }
    public var count: Int { maxValues.count }

    /// Reduces buckets `range` (indices) to one min/max/rms triple.
    public func reduce(_ lo: Int, _ hi: Int) -> (Float, Float, Float) {
        let a = max(0, lo), b = min(count, hi)
        guard b > a else { return (0, 0, 0) }
        var mn: Float = 0, mx: Float = 0, rr: Float = 0
        for i in a..<b {
            if minValues[i] < mn { mn = minValues[i] }
            if maxValues[i] > mx { mx = maxValues[i] }
            if rmsValues[i] > rr { rr = rmsValues[i] }
        }
        return (mn, mx, rr)
    }
}

/// Everything the app shows for one source file.
public struct SourceAnalysis: Sendable {
    public var url: URL
    public var sampleRate: Double
    public var channels: Int
    public var frameCount: Int
    public var bitDepth: Int
    public var isFloat: Bool
    public var formatName: String
    public var markers: [AudioMarker]          // visible markers (no Logic timestamp), time order
    public var parts: [AudioPart]
    public var whole: LoudnessResult           // whole-file timelines
    public var partResults: [LoudnessResult]   // same order as `parts`, each measured on its own
    public var waveform: WaveformEnvelope

    public var duration: Double { Double(frameCount) / sampleRate }
}

public enum SourceAnalyzer {
    /// Reads the markers, then decodes the file once, feeding the whole-file analyzer, one
    /// analyzer per part and the waveform envelope.
    public static func analyze(url: URL,
                               progress: ((Double) -> Void)? = nil,
                               isCancelled: (() -> Bool)? = nil) throws -> SourceAnalysis {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let sampleRate = format.sampleRate
        let total = Int(file.length)

        // container info (markers, bit depth)
        var markers: [AudioMarker] = []
        var bitDepth = Int(file.fileFormat.streamDescription.pointee.mBitsPerChannel)
        let isFloat = (file.fileFormat.streamDescription.pointee.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        var formatName = url.pathExtension.uppercased()
        if let info = try? AIFFParser.parse(url: url) {
            markers = info.visibleMarkers
            if info.bitDepth > 0 { bitDepth = info.bitDepth }
            formatName = info.isAIFC ? "AIFC" : "AIFF"
        } else if url.pathExtension.lowercased().hasPrefix("wav") {
            formatName = "WAV"
        }
        if bitDepth <= 0 { bitDepth = 24 }

        let base = url.deletingPathExtension().lastPathComponent
        let parts = PartBuilder.parts(markers: markers, totalFrames: total, fallbackName: base)

        var wholeOpts = AnalyzerOptions()
        wholeOpts.expectedFrames = total
        wholeOpts.computeSpectrum = false
        let whole = LoudnessAnalyzer(sampleRate: sampleRate, channelCount: channels, options: wholeOpts)
        let partAnalyzers: [LoudnessAnalyzer] = parts.map { p in
            var o = AnalyzerOptions()
            o.expectedFrames = p.frameCount
            return LoudnessAnalyzer(sampleRate: sampleRate, channelCount: channels, options: o)
        }

        // waveform: 5 ms buckets (enough for zooming in on a marker)
        let bucket = max(1, Int((sampleRate / 200).rounded()))
        let bucketCount = (total + bucket - 1) / bucket
        var wMin = [Float](repeating: 0, count: bucketCount)
        var wMax = [Float](repeating: 0, count: bucketCount)
        var wRms = [Float](repeating: 0, count: bucketCount)
        var curBucket = 0, inBucket = 0
        var bMin: Float = 0, bMax: Float = 0
        var bSq: Double = 0

        let chunk: AVAudioFrameCount = 65_536
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            throw AudioFileAnalysisError.cannotAllocateBuffer
        }
        var position = 0
        var lastReported = -1.0
        while position < total {
            if isCancelled?() == true { throw AudioFileAnalysisError.cancelled }
            try file.read(into: buffer, frameCount: chunk)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let data = buffer.floatChannelData else { throw AudioFileAnalysisError.noChannelData }
            let ptrs = (0..<channels).map { UnsafePointer(data[$0]) }
            whole.process(ptrs, frameCount: n)

            let chunkStart = position, chunkEnd = position + n
            for (k, p) in parts.enumerated() {
                let a = max(p.startFrame, chunkStart), b = min(p.endFrame, chunkEnd)
                guard b > a else { continue }
                let off = a - chunkStart
                partAnalyzers[k].process(ptrs.map { $0 + off }, frameCount: b - a)
            }

            for i in 0..<n {
                var sq: Float = 0
                for c in 0..<channels {
                    let v = data[c][i]
                    if v < bMin { bMin = v }
                    if v > bMax { bMax = v }
                    sq += v * v
                }
                bSq += Double(sq) / Double(channels)
                inBucket += 1
                if inBucket == bucket {
                    if curBucket < bucketCount {
                        wMin[curBucket] = bMin; wMax[curBucket] = bMax
                        wRms[curBucket] = Float((bSq / Double(inBucket)).squareRoot())
                    }
                    curBucket += 1; inBucket = 0; bMin = 0; bMax = 0; bSq = 0
                }
            }
            position = chunkEnd
            if let progress, total > 0 {
                let p = Double(position) / Double(total)
                if p - lastReported >= 0.02 { lastReported = p; progress(min(0.99, p)) }
            }
        }
        if inBucket > 0, curBucket < bucketCount {
            wMin[curBucket] = bMin; wMax[curBucket] = bMax
            wRms[curBucket] = Float((bSq / Double(inBucket)).squareRoot())
        }
        progress?(1)

        return SourceAnalysis(
            url: url, sampleRate: sampleRate, channels: channels, frameCount: total,
            bitDepth: bitDepth, isFloat: isFloat, formatName: formatName,
            markers: markers, parts: parts,
            whole: whole.finish(), partResults: partAnalyzers.map { $0.finish() },
            waveform: WaveformEnvelope(bucketFrames: bucket, sampleRate: sampleRate,
                                       minValues: wMin, maxValues: wMax, rmsValues: wRms))
    }

    /// Measures frames [start, end) of a file on their own (used after a part's region is edited).
    public static func measure(url: URL, startFrame: Int, endFrame: Int) throws -> LoudnessResult {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        let end = min(endFrame, Int(file.length))
        var o = AnalyzerOptions()
        o.expectedFrames = max(0, end - startFrame)
        let analyzer = LoudnessAnalyzer(sampleRate: format.sampleRate, channelCount: channels, options: o)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
            throw AudioFileAnalysisError.cannotAllocateBuffer
        }
        file.framePosition = AVAudioFramePosition(max(0, startFrame))
        var left = end - max(0, startFrame)
        while left > 0 {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(65_536, left)))
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let data = buffer.floatChannelData else { throw AudioFileAnalysisError.noChannelData }
            analyzer.process((0..<channels).map { UnsafePointer(data[$0]) }, frameCount: n)
            left -= n
        }
        return analyzer.finish()
    }

    /// Measures a written file (used by the export correction loop and the self-test).
    public static func measure(url: URL, spectrum: Bool = false) throws -> LoudnessResult {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let channels = Int(format.channelCount)
        var o = AnalyzerOptions()
        o.computeSpectrum = spectrum
        o.expectedFrames = Int(file.length)
        let analyzer = LoudnessAnalyzer(sampleRate: format.sampleRate, channelCount: channels, options: o)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 65_536) else {
            throw AudioFileAnalysisError.cannotAllocateBuffer
        }
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: 65_536)
            let n = Int(buffer.frameLength)
            if n == 0 { break }
            guard let data = buffer.floatChannelData else { throw AudioFileAnalysisError.noChannelData }
            analyzer.process((0..<channels).map { UnsafePointer(data[$0]) }, frameCount: n)
        }
        return analyzer.finish()
    }
}

public enum AudioFileAnalysisError: LocalizedError {
    case cannotAllocateBuffer
    case noChannelData
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .cannotAllocateBuffer: return "Could not allocate an audio buffer."
        case .noChannelData: return "The decoder returned no audio data."
        case .cancelled: return "Cancelled."
        }
    }
}
