import Foundation
import AVFoundation
import LoudnessKit
import SplitterCore

// splitter — command-line companion of AIFF Splitter.
//   splitter --info FILE.aif                       markers, parts and per-part loudness
//   splitter --export FILE.aif --out DIR [options] export parts
//   splitter --selftest

func printUsage() {
    print("""
    usage: splitter --info FILE
           splitter --export FILE --out DIR [--format wav|flac|mp3] [--bits 16|24|32] [--rate HZ]
                    [--fade-in MS] [--fade-out MS] [--number START] [--suffix TEXT]
                    [--target LUFS --ceiling dBTP --mode gain|safe|limiter [--common-gain]]
                    [--parts 1,3]
           splitter --selftest
    """)
}

func s1Inverted(_ x: [Float]) -> [Float] { x.map { -$0 } }

// MARK: - Loudness core self-test (from LUFSMeter)


// MARK: - Self-test with synthetic EBU-style signals

func sine(freq: Double, dbfs: Double, seconds: Double, sampleRate: Double, phase: Double = 0) -> [Float] {
    let n = Int(seconds * sampleRate)
    let a = pow(10.0, dbfs / 20.0)
    return (0..<n).map { Float(a * sin(2 * Double.pi * freq * Double($0) / sampleRate + phase)) }
}

func analyze(_ channels: [[Float]], sampleRate: Double, chunk: Int = 4096) -> LoudnessResult {
    let analyzer = LoudnessAnalyzer(sampleRate: sampleRate, channelCount: channels.count)
    let frames = channels[0].count
    var offset = 0
    while offset < frames {
        let n = min(chunk, frames - offset)
        var ptrs: [UnsafeMutablePointer<Float>] = []
        for ch in channels {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            ch.withUnsafeBufferPointer { src in p.initialize(from: src.baseAddress! + offset, count: n) }
            ptrs.append(p)
        }
        analyzer.process(ptrs.map { UnsafePointer($0) }, frameCount: n)
        ptrs.forEach { $0.deallocate() }
        offset += n
    }
    return analyzer.finish()
}

func runSelfTest() -> Bool {
    var failures = 0
    func check(_ name: String, _ value: Double?, _ expected: Double, _ tol: Double) {
        let ok = value.map { abs($0 - expected) <= tol } ?? false
        if !ok { failures += 1 }
        print("\(ok ? "PASS" : "FAIL")  \(name): \(Fmt.num(value, 2)) (expected \(Fmt.num(expected, 2)) ±\(tol))")
    }

    for sr in [44_100.0, 48_000.0, 96_000.0] {
        // EBU Tech 3341 case 1: stereo 1 kHz sine at −23 dBFS → −23.0 LUFS
        let s = sine(freq: 1000, dbfs: -23, seconds: 20, sampleRate: sr)
        let r = analyze([s, s], sampleRate: sr)
        check("I, 1 kHz −23 dBFS stereo @\(Int(sr))", r.integrated, -23, 0.1)
        check("M max, same", r.maxMomentary, -23, 0.1)
        check("S max, same", r.maxShortTerm, -23, 0.1)
    }

    // Tech 3341 case 3: −36 / −23 / −36 dBFS (10 s / 60 s / 10 s) → −23.0 (relative gate)
    let sr = 48_000.0
    let quiet = sine(freq: 1000, dbfs: -36, seconds: 10, sampleRate: sr)
    let loud = sine(freq: 1000, dbfs: -23, seconds: 60, sampleRate: sr)
    let gated = quiet + loud + quiet
    check("I, gating −36/−23/−36", analyze([gated, gated], sampleRate: sr).integrated, -23, 0.1)

    // Tech 3342 case 1: −20 then −30 dBFS, 20 s each → LRA 10 LU
    let a = sine(freq: 1000, dbfs: -20, seconds: 20, sampleRate: sr)
    let b = sine(freq: 1000, dbfs: -30, seconds: 20, sampleRate: sr)
    check("LRA, −20/−30", analyze([a + b, a + b], sampleRate: sr).loudnessRange, 10, 1)

    // Tech 3342 case 3: −40 / −20 / −40 dBFS (20 s each) → LRA 20 LU... ±1
    let c = sine(freq: 1000, dbfs: -40, seconds: 20, sampleRate: sr)
    let d = sine(freq: 1000, dbfs: -20, seconds: 20, sampleRate: sr)
    check("LRA, −40/−20/−40", analyze([c + d + c, c + d + c], sampleRate: sr).loudnessRange, 20, 1)

    // True peak: fs/4 sine, 45° phase, amplitude 1 → samples at −3.01 dBFS, true peak 0 dBTP
    let tp = sine(freq: sr / 4, dbfs: 0, seconds: 2, sampleRate: sr, phase: Double.pi / 4)
    let tpr = analyze([tp, tp], sampleRate: sr)
    check("Sample peak, fs/4 @45°", tpr.samplePeak, -3.01, 0.05)
    check("True peak, fs/4 @45°", tpr.truePeak, 0, 0.2)

    // Mono: 1 kHz −20 dBFS single channel → −23.0 LUFS (one channel weighted 1.0)
    let m = sine(freq: 1000, dbfs: -20, seconds: 10, sampleRate: sr)
    check("I, mono −20 dBFS", analyze([m], sampleRate: sr).integrated, -23.0, 0.1)

    // Correlation: out-of-phase stereo → −1
    let inv = s1Inverted(m)
    let corr = analyze([m, inv], sampleRate: sr)
    check("Correlation, inverted", corr.correlation, -1, 0.01)

    // Limiter: dense signal +6 dB into a −1 dBTP ceiling
    var seed: UInt32 = 12345
    func noise() -> Float {
        seed = seed &* 1_664_525 &+ 1_013_904_223
        return Float(Int32(bitPattern: seed)) / Float(Int32.max)
    }
    let n = Int(sr * 6)
    var left = [Float](repeating: 0, count: n)
    for k in 0..<n {
        let t = Double(k) / sr
        var v = 0.25 * noise() + Float(0.3 * sin(2 * Double.pi * 11_025 * t + 0.7))
        let inBeat = k % 12_000
        if inBeat < 3000 {
            v += Float(0.9 * exp(-Double(inBeat) / 300) * sin(2 * Double.pi * 60 * Double(inBeat) / sr))
        }
        left[k] = v
    }
    let peak = left.map { abs($0) }.max() ?? 1
    left = left.map { $0 / peak * 0.98 * 1.995 }   // normalise to 0.98 and add +6 dB
    let right = left.enumerated().map { 0.8 * $0.element + 0.2 * left[max(0, $0.offset - 50)] }
    let limiter = TruePeakLimiter(sampleRate: sr, channels: 2, ceilingDB: -1.0 - PartExporter.limiterMargin)
    var outL = [Float](repeating: 0, count: n + limiter.latency)
    var outR = outL
    var inL = left + [Float](repeating: 0, count: limiter.latency)
    var inR = right + [Float](repeating: 0, count: limiter.latency)
    inL.withUnsafeMutableBufferPointer { a in inR.withUnsafeMutableBufferPointer { b in
        outL.withUnsafeMutableBufferPointer { c in outR.withUnsafeMutableBufferPointer { d in
            var off = 0
            let total = a.count
            while off < total {
                let m = min(4096, total - off)
                limiter.process([UnsafePointer(a.baseAddress! + off), UnsafePointer(b.baseAddress! + off)],
                                [c.baseAddress! + off, d.baseAddress! + off], frameCount: m)
                off += m
            }
        } }
    } }
    let limited = analyze([Array(outL[limiter.latency...]), Array(outR[limiter.latency...])], sampleRate: sr)
    let unlimited = analyze([left, right], sampleRate: sr)
    print("      limiter input TP \(Fmt.num(unlimited.truePeak, 2)) dBTP, max reduction \(Fmt.num(limiter.maxReductionDB, 2)) dB")
    let tpOK = limited.truePeak <= -1.0
    if !tpOK { failures += 1 }
    print("\(tpOK ? "PASS" : "FAIL")  Limiter output true peak: \(Fmt.num(limited.truePeak, 2)) dBTP (ceiling −1.00)")
    check("Limiter keeps length", Double(limited.frameCount), Double(n), 0.5)

    // Fix plan arithmetic
    let plan = FixPlan.make(integrated: -20, truePeak: -3, target: -14, ceiling: -1, mode: .peakSafe)
    check("Plan peak-safe gain (−20 → −14, TP −3, ceiling −1)", plan.gainDB, 2, 0.001)
    let plan2 = FixPlan.make(integrated: -20, truePeak: -3, target: -14, ceiling: -1, mode: .limiter)
    check("Plan limiter gain", plan2.gainDB, 6, 0.001)
    check("Plan limiter work", plan2.overCeilingDB, 4, 0.001)

    print(failures == 0 ? "\nAll tests passed." : "\n\(failures) test(s) failed.")
    return failures == 0
}


// MARK: - Splitter tests: markers, parts, per-part analysis, export

func fileBits(_ url: URL) -> Int? {
    guard let f = try? AVAudioFile(forReading: url) else { return nil }
    let d = f.fileFormat.streamDescription.pointee
    if d.mFormatID == kAudioFormatLinearPCM { return Int(d.mBitsPerChannel) }
    if d.mFormatID == kAudioFormatFLAC {
        switch d.mFormatFlags { case 1: return 16; case 2: return 20; case 3: return 24; case 4: return 32; default: return nil }
    }
    return nil
}

func readAll(_ url: URL) -> (rate: Double, data: [[Float]])? {
    guard let f = try? AVAudioFile(forReading: url),
          let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)) else { return nil }
    try? f.read(into: b)
    let ch = Int(f.processingFormat.channelCount)
    let n = Int(b.frameLength)
    return (f.processingFormat.sampleRate, (0..<ch).map { c in Array(UnsafeBufferPointer(start: b.floatChannelData![c], count: n)) })
}

func windowPeak(_ x: [Float], _ from: Int, _ to: Int) -> Float {
    var p: Float = 0
    for i in max(0, from)..<min(x.count, to) { p = max(p, abs(x[i])) }
    return p
}

func runSplitterTests() -> Bool {
    var failures = 0
    func ok(_ name: String, _ cond: Bool, _ detail: String = "") {
        if !cond { failures += 1 }
        print("\(cond ? "PASS" : "FAIL")  \(name)\(detail.isEmpty ? "" : ": \(detail)")")
    }
    func near(_ name: String, _ v: Double?, _ e: Double, _ tol: Double) {
        ok(name, v.map { abs($0 - e) <= tol } ?? false, "\(Fmt.num(v, 2)) (expected \(Fmt.num(e, 2)) ±\(tol))")
    }

    print("\nAIFF markers and parts:")
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("splitter-selftest-\(UUID().uuidString)")
    try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let sr = 48_000.0
    let total = Int(sr * 20)
    var l = [Float](repeating: 0, count: total)
    func fill(_ from: Double, _ to: Double, _ dbfs: Double) {
        let a = pow(10.0, dbfs / 20.0)
        for k in Int(from * sr)..<Int(to * sr) { l[k] = Float(a * sin(2 * Double.pi * 1000 * Double(k) / sr)) }
    }
    fill(1, 6, -23); fill(8, 14, -20); fill(14, 16.5, -30); fill(16.5, 20, -18)
    let src = dir.appendingPathComponent("test.aif")
    let macRomanCafe: [UInt8] = Array("Caf".utf8) + [0x8E]           // "Café" in Mac Roman
    let utf8Song = Array("Píseň".utf8)
    do {
        try AIFFWriter.write(url: src, channels: [l, l], sampleRate: sr, markers: [
            (4, 0, Array("Timestamp: 172896000".utf8)),
            (1, Int(1 * sr), Array("Intro".utf8)),
            (3, Int(6 * sr), Array("end".utf8)),
            (2, Int(8 * sr), Array("B part".utf8)),
            (5, Int(14 * sr), macRomanCafe),
            (6, Int(16.5 * sr), utf8Song),
        ])
    } catch {
        print("FAIL  writing test AIFF: \(error.localizedDescription)"); return false
    }
    guard let info = try? AIFFParser.parse(url: src) else { print("FAIL  parsing test AIFF"); return false }
    near("COMM sample rate (80-bit float)", info.sampleRate, 48_000, 0.001)
    ok("COMM frames / bits", info.frameCount == total && info.bitDepth == 24 && info.channels == 2)
    ok("Markers sorted by position", info.markers.map(\.id) == [4, 1, 3, 2, 5, 6], "\(info.markers.map(\.id))")
    ok("Logic timestamp hidden", info.visibleMarkers.count == 5)
    ok("Mac Roman name decoded", info.markers.contains { $0.name == "Café" }, info.markers.map(\.name).joined(separator: ", "))
    ok("UTF-8 name decoded", info.markers.contains { $0.name == "Píseň" })

    let parts = PartBuilder.parts(markers: info.markers, totalFrames: total)
    let expected: [(String, Double, Double, Bool)] = [("Intro", 1, 6, true), ("B part", 8, 14, false),
                                                      ("Café", 14, 16.5, false), ("Píseň", 16.5, 20, false)]
    let partsOK = parts.count == expected.count && zip(parts, expected).allSatisfy { p, e in
        p.name == e.0 && p.startFrame == Int(e.1 * sr) && p.endFrame == Int(e.2 * sr) && p.endedByEndMarker == e.3
    }
    ok("Parts from markers (end markers optional)", partsOK,
       parts.map { "\($0.name) \(Fmt.num($0.start(sr), 1))–\(Fmt.num($0.end(sr), 1))" }.joined(separator: " | "))
    let noMarkers = PartBuilder.parts(markers: [], totalFrames: 100, fallbackName: "whole")
    ok("No markers → whole file", noMarkers.count == 1 && noMarkers[0].frameCount == 100)

    print("\nSingle-pass analysis:")
    guard let a = try? SourceAnalyzer.analyze(url: src) else { print("FAIL  analysing test AIFF"); return false }
    ok("Parts in analysis", a.parts.count == 4 && a.partResults.count == 4)
    near("Part 1 I (−23 dBFS sine)", a.partResults[0].integrated, -23, 0.15)
    near("Part 2 I (−20 dBFS sine)", a.partResults[1].integrated, -20, 0.15)
    near("Part 3 I (−30 dBFS sine)", a.partResults[2].integrated, -30, 0.15)
    near("Part 4 I (−18 dBFS sine)", a.partResults[3].integrated, -18, 0.15)
    ok("Part < 3 s has no short-term / LRA", a.partResults[2].maxShortTerm == nil && a.partResults[2].loudnessRange == nil)
    ok("Part ≥ 3 s has short-term", a.partResults[3].maxShortTerm != nil)
    ok("Waveform envelope", a.waveform.count == (total + a.waveform.bucketFrames - 1) / a.waveform.bucketFrames
       && abs(Double(a.waveform.reduce(0, a.waveform.count).1) - pow(10, -18.0 / 20)) < 0.01)

    let re = try? SourceAnalyzer.measure(url: src, startFrame: a.parts[1].startFrame, endFrame: a.parts[1].endFrame)
    ok("Re-measure an edited region matches", abs((re?.integrated ?? 0) - (a.partResults[1].integrated ?? 1)) < 0.01)

    print("\nSettings file (re-apply after a new bounce):")
    let session = SplitterSession(sourceFileName: "test.aif", parts: [
        .init(markerName: "Intro", occurrence: 0, name: "Úvod", startOffset: -0.5, endOffset: 0.25, checked: false, correctionMode: .limiter),
        .init(markerName: "Verse", occurrence: 1, name: "Verse 2", startOffset: 0, endOffset: 0, checked: true, correctionMode: nil),
        .init(markerName: "Gone", occurrence: 0, name: "Gone", startOffset: 0, endOffset: 0, checked: true, correctionMode: nil),
    ], export: ExportSettings(), keepSourceBits: true, naming: NamingScheme(), overwrite: false, outputFolder: nil,
       correctionMode: .gainOnly, correctionTarget: -16, correctionCeiling: -1, commonGain: false,
       contentKind: "music", profileID: UUID(), previewAsExported: true)
    let sessURL = dir.appendingPathComponent("test.aiffsplitter.json")
    let reread = try? { try session.write(to: sessURL); return try SplitterSession.read(from: sessURL) }()
    ok("JSON round trip", reread?.parts == session.parts && reread?.correctionTarget == -16)
    ok("Default file name", SplitterSession.defaultURL(for: src).lastPathComponent == "test.aiffsplitter.json")
    let m = session.match(markerNames: ["Intro", "Verse", "Chorus", "verse"])
    ok("Match by marker name + occurrence", m.matched[0]?.name == "Úvod" && m.matched[3]?.name == "Verse 2"
       && m.matched[1] == nil && m.matched[2] == nil && m.unmatched.map(\.markerName) == ["Gone"])

    print("\nNaming:")
    var naming = NamingScheme()
    naming.numbered = true; naming.startNumber = "01"; naming.separator = " "; naming.suffix = "_v2"
    let n1 = naming.fileName(index: 1, name: "A/B: x", ext: "wav")
    ok("Numbered + suffix + sanitised", n1 == "02 A-B- x_v2.wav", n1)
    naming.startNumber = "7"; naming.suffix = ""
    let n2 = naming.fileName(index: 3, name: "Café", ext: "flac")
    ok("Start number without padding", n2 == "10 Café.flac", n2)

    print("\nExport (part \"B part\", 6 s, fades 500 / 1500 ms):")
    let part = a.parts[1]
    func job(_ name: String, _ s: ExportSettings, _ c: LoudnessCorrection = .none) -> PartExportJob {
        PartExportJob(source: src, startFrame: part.startFrame, endFrame: part.endFrame,
                      destination: dir.appendingPathComponent(name + "." + s.format.fileExtension),
                      title: part.name, settings: s, correction: c)
    }
    var s = ExportSettings()
    do {
        let o = try PartExporter.run(job("wav24", s))
        if let (rate, d) = readAll(o.destination) {
            let x = d[0]
            ok("WAV 24: length exact", x.count == part.frameCount, "\(x.count) frames")
            ok("WAV 24: bit depth", fileBits(o.destination) == 24 && rate == sr)
            let mid = windowPeak(x, Int(2.5 * sr), Int(3.0 * sr))
            near("Body level unchanged", Double(mid), pow(10, -20.0 / 20), 0.002)
            ok("Fade-in starts at silence", abs(x[0]) < 1e-4 && windowPeak(x, 0, 48) < 0.01)
            let atHalfIn = windowPeak(x, Int(0.245 * sr), Int(0.255 * sr)) / mid
            near("S-curve fade-in at 250 ms ≈ 0.5", Double(atHalfIn), 0.5, 0.05)
            let atHalfOut = windowPeak(x, x.count - Int(0.755 * sr), x.count - Int(0.745 * sr)) / mid
            near("S-curve fade-out 750 ms before end ≈ 0.5", Double(atHalfOut), 0.5, 0.05)
            ok("Fade-out ends at silence", abs(x[x.count - 1]) < 1e-4)
        } else { ok("WAV 24 readable", false) }

        // playback preview: same processing, starting in the middle of the part
        let begin = part.frameCount - Int(0.76 * sr)
        let pv = try ProcessedPart(url: src, startFrame: part.startFrame, endFrame: part.endFrame, beginAt: begin,
                                   settings: s, correction: .none)
        if let buf = AVAudioPCMBuffer(pcmFormat: pv.format, frameCapacity: 16_384) {
            var got: [Float] = []
            while true {
                let n = try pv.next(into: buf, maxFrames: 16_384)
                if n == 0 { break }
                got += Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: n))
            }
            let rel = windowPeak(got, 0, Int(0.02 * sr)) / Float(pow(10, -20.0 / 20))
            ok("Preview from mid-part keeps fade position", got.count == part.frameCount - begin && abs(rel - 0.5) < 0.06,
               "\(got.count) frames, level \(Fmt.num(Double(rel), 2)) of body at 750 ms before end")
        }

        s.bitDepth = 16
        let o16 = try PartExporter.run(job("wav16", s))
        ok("WAV 16 (dithered)", fileBits(o16.destination) == 16)
        s.bitDepth = 32
        let o32 = try PartExporter.run(job("wav32", s))
        ok("WAV 32-bit float", fileBits(o32.destination) == 32)

        s.bitDepth = 24; s.sampleRate = 44_100
        let rs = try PartExporter.run(job("wav-44k", s))
        if let (rate, d) = readAll(rs.destination) {
            let want = Int((Double(part.frameCount) * 44_100 / sr).rounded())
            ok("HQ resample 48 → 44.1 kHz", rate == 44_100 && abs(d[0].count - want) <= 2, "\(d[0].count) frames (expected \(want))")
            let mid = windowPeak(d[0], Int(2.5 * 44_100), Int(3.0 * 44_100))
            near("Resampled level", Double(mid), pow(10, -20.0 / 20), 0.003)
        } else { ok("Resampled file readable", false) }
        s.sampleRate = 96_000
        let up = try PartExporter.run(job("wav-96k", s))
        ok("Upsample 48 → 96 kHz", readAll(up.destination).map { $0.rate == 96_000 && abs($0.data[0].count - part.frameCount * 2) <= 2 } ?? false)
        s.sampleRate = nil

        s.format = .flac; s.bitDepth = 24
        let f24 = try PartExporter.run(job("flac24", s))
        ok("FLAC 24", fileBits(f24.destination) == 24 && (readAll(f24.destination)?.data[0].count ?? 0) == part.frameCount)
        s.bitDepth = 16
        let f16 = try PartExporter.run(job("flac16", s))
        ok("FLAC 16", fileBits(f16.destination) == 16)

        print("\nLoudness correction (−20 LUFS part → −14 LUFS, ceiling −1 dBTP):")
        s.format = .wav; s.bitDepth = 24
        for mode in [CorrectionMode.limiter, .gainOnly, .peakSafe] {
            let plan = CorrectionPlanner.plan(results: [a.partResults[1]], mode: mode, target: -14, ceiling: -1, commonGain: false)[0]
            let o = try PartExporter.run(job("corr-\(mode.rawValue)", s, plan.correction))
            let m = o.measured
            switch mode {
            case .limiter, .gainOnly:
                ok("\(mode.label)", abs((m?.integrated ?? 0) + 14) <= 0.2 && (mode == .gainOnly || (m?.truePeak ?? 0) <= -0.95),
                   "I \(Fmt.num(m?.integrated, 2)), TP \(Fmt.num(m?.truePeak, 2)), gain \(Fmt.num(o.finalGainDB, 2)) dB, passes \(o.passes)")
            default:
                ok("\(mode.label)", (m?.truePeak ?? 0) <= -0.95,
                   "I \(Fmt.num(m?.integrated, 2)), TP \(Fmt.num(m?.truePeak, 2))")
            }
        }
        let common = CorrectionPlanner.plan(results: [a.partResults[1], a.partResults[3]], mode: .gainOnly, target: -14, ceiling: -1, commonGain: true)
        ok("Common gain keeps the balance", abs(common[0].correction.gainDB - common[1].correction.gainDB) < 1e-9
           && common[0].correction.matchTargetLUFS == nil, "gain \(Fmt.num(common[0].correction.gainDB, 2)) dB for both")

        if PartExporter.mp3EncoderName != nil {
            s.format = .mp3; s.mp3Kbps = 320
            let plan = CorrectionPlanner.plan(results: [a.partResults[1]], mode: .limiter, target: -14, ceiling: -1, commonGain: false)[0]
            let o = try PartExporter.run(job("mp3", s, plan.correction))
            ok("MP3 320 via \(o.encoder) with correction", abs((o.measured?.integrated ?? 0) + 14) <= 0.3 && (o.measured?.truePeak ?? 0) <= -0.9,
               "I \(Fmt.num(o.measured?.integrated, 2)), TP \(Fmt.num(o.measured?.truePeak, 2)), passes \(o.passes)")
            s.mp3VBR = true; s.mp3VBRQuality = 2
            let v = try PartExporter.run(job("mp3vbr", s))
            ok("MP3 VBR V2 via \(v.encoder)", (v.measured?.frameCount ?? 0) > part.frameCount - 2400,
               "\(Fmt.num(Double((try? FileManager.default.attributesOfItem(atPath: v.destination.path)[.size] as? Int) ?? 0) / 1000, 0)) kB")
            s.mp3VBR = false
        } else {
            print("SKIP  MP3 (no lame/ffmpeg installed)")
        }

        print("\nPer-part correction and advice:")
        let modes: [CorrectionMode] = [.none, .gainOnly, .none, .limiter]
        let pp = CorrectionPlanner.plan(results: a.partResults, modes: modes, target: -14, ceiling: -1, commonGain: false)
        ok("Per-part modes", pp[0].correction.isNone && pp[2].correction.isNone
           && abs(pp[1].correction.gainDB - 6) < 0.05 && abs(pp[3].correction.gainDB - 4) < 0.05,
           pp.map { Fmt.num($0.correction.gainDB, 2) }.joined(separator: " / "))
        let ppc = CorrectionPlanner.plan(results: a.partResults, modes: modes, target: -14, ceiling: -1, commonGain: true)
        ok("Common gain only over corrected parts", ppc[0].correction.isNone && abs(ppc[1].correction.gainDB - ppc[3].correction.gainDB) < 1e-9)
        let yt = TargetProfile.defaults[0]   // YouTube music: −14 ±1, turns down only
        let adv = a.partResults.map { CorrectionAdvisor.advise($0, profile: yt, target: -14, ceiling: -1) }
        ok("Traffic light: −20 LUFS on YouTube → recommended", adv[1].need == .recommended, adv[1].reason)
        var onTarget = a.partResults[1]; onTarget.integrated = -14.3; onTarget.truePeak = -2
        ok("Traffic light: on target → not needed", CorrectionAdvisor.advise(onTarget, profile: yt, target: -14, ceiling: -1).need == .notNeeded)
        var loud = onTarget; loud.integrated = -12; loud.truePeak = -1.5
        ok("Traffic light: 2 LU loud on a turn-down platform → optional", CorrectionAdvisor.advise(loud, profile: yt, target: -14, ceiling: -1).need == .optional)
        var hot = onTarget; hot.truePeak = 0.3
        let hotAdv = CorrectionAdvisor.advise(hot, profile: yt, target: -14, ceiling: -1)
        ok("Traffic light: true peak over → recommended, limiter", hotAdv.need == .recommended && hotAdv.suggestedMode == .limiter, hotAdv.reason)
    } catch {
        failures += 1
        print("FAIL  export: \(error.localizedDescription)")
    }

    print(failures == 0 ? "\nAll splitter tests passed." : "\n\(failures) splitter test(s) failed.")
    return failures == 0
}

// MARK: - Commands

func printInfo(_ url: URL) throws {
    let a = try SourceAnalyzer.analyze(url: url)
    print("\(url.lastPathComponent): \(a.formatName) \(a.bitDepth)-bit, \(Int(a.sampleRate)) Hz, \(a.channels) ch, \(Fmt.time(a.duration))")
    print("Whole file: I \(Fmt.lufs(a.whole.integrated)), TP \(Fmt.dbtp(a.whole.truePeak)), LRA \(Fmt.lu(a.whole.loudnessRange))")
    print("\nMarkers:")
    for m in a.markers { print("  \(Fmt.time(Double(m.frame) / a.sampleRate).padding(toLength: 9, withPad: " ", startingAt: 0)) [\(m.id)] \(m.name)") }
    print("\nParts:")
    for (p, r) in zip(a.parts, a.partResults) {
        let name = p.name.padding(toLength: 30, withPad: " ", startingAt: 0)
        print("  \(p.id + 1). \(name) \(Fmt.time(p.start(a.sampleRate)))–\(Fmt.time(p.end(a.sampleRate)))  I \(Fmt.num(r.integrated))  LRA \(Fmt.num(r.loudnessRange))  S max \(Fmt.num(r.maxShortTerm))  TP \(Fmt.num(r.truePeak))\(p.endedByEndMarker ? "  [end marker]" : "")")
    }
}

func value(_ args: [String], _ key: String) -> String? {
    guard let i = args.firstIndex(of: key), i + 1 < args.count else { return nil }
    return args[i + 1]
}

func runExport(_ args: [String]) throws {
    guard let file = value(args, "--export"), let out = value(args, "--out") else { printUsage(); exit(1) }
    let url = URL(fileURLWithPath: file)
    let outDir = URL(fileURLWithPath: out, isDirectory: true)
    let a = try SourceAnalyzer.analyze(url: url)
    var s = ExportSettings()
    s.bitDepth = a.isFloat ? 32 : a.bitDepth
    if let f = value(args, "--format"), let fmt = OutputFormat(rawValue: f) { s.format = fmt }
    if let b = value(args, "--bits").flatMap(Int.init) { s.bitDepth = b }
    if let r = value(args, "--rate").flatMap(Double.init) { s.sampleRate = r }
    if let v = value(args, "--fade-in").flatMap(Double.init) { s.fadeInMs = v }
    if let v = value(args, "--fade-out").flatMap(Double.init) { s.fadeOutMs = v }
    var naming = NamingScheme()
    if let n = value(args, "--number") { naming.numbered = true; naming.startNumber = n }
    if let x = value(args, "--suffix") { naming.suffix = x }
    var indices = Array(a.parts.indices)
    if let list = value(args, "--parts") { indices = list.split(separator: ",").compactMap { Int($0).map { $0 - 1 } }.filter { a.parts.indices.contains($0) } }
    var mode = CorrectionMode.none
    switch value(args, "--mode") {
    case "gain": mode = .gainOnly
    case "safe": mode = .peakSafe
    case "limiter": mode = .limiter
    default: if value(args, "--target") != nil { mode = .limiter }
    }
    let target = value(args, "--target").flatMap(Double.init) ?? -14
    let ceiling = value(args, "--ceiling").flatMap(Double.init) ?? -1
    let plans = CorrectionPlanner.plan(results: indices.map { a.partResults[$0] }, mode: mode, target: target,
                                       ceiling: ceiling, commonGain: args.contains("--common-gain"))
    for (k, idx) in indices.enumerated() {
        let p = a.parts[idx]
        let dst = outDir.appendingPathComponent(naming.fileName(index: k, name: p.name, ext: s.format.fileExtension))
        let o = try PartExporter.run(PartExportJob(source: url, startFrame: p.startFrame, endFrame: p.endFrame,
                                                   destination: dst, title: p.name, settings: s, correction: plans[k].correction),
                                     stage: { print("  · \($0)") })
        print("✓ \(dst.lastPathComponent)  I \(Fmt.num(o.measured?.integrated))  TP \(Fmt.num(o.measured?.truePeak))  gain \(Fmt.num(o.finalGainDB, signed: true)) dB")
    }
}

let args = Array(CommandLine.arguments.dropFirst())
if args.isEmpty { printUsage(); exit(1) }
if args.contains("--selftest") {
    let core = runSelfTest()
    let splitter = runSplitterTests()
    exit(core && splitter ? 0 : 1)
}
do {
    if let f = value(args, "--info") {
        try printInfo(URL(fileURLWithPath: f))
    } else if args.contains("--export") {
        try runExport(args)
    } else {
        printUsage(); exit(1)
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    exit(1)
}
