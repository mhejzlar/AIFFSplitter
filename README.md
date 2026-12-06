# AIFF Splitter

macOS app (SwiftUI, macOS 14+) that splits an AIFF bounced from Logic Pro into parts defined by its markers, with per-part loudness analysis and export.

## Build

```bash
./build.sh                       # release build, self-test, signed app in build/
open "build/AIFF Splitter.app"
```

The CLI `build/splitter` does the same from the terminal: `--info FILE`, `--export FILE --out DIR …`, `--selftest`.

## How parts are found
- Markers come from the AIFF `MARK` chunk, sorted by position. Logic's "Timestamp: N" marker is hidden.
- Each named marker starts a part that runs to the next marker. A marker named `end` closes a part and starts none. The last part runs to the file end.
- Names: UTF-8 if valid, otherwise Mac Roman.

## Features
- Timeline: waveform, short-term / momentary loudness, per-part integrated loudness, target band, markers. Scroll to pan, ⌘-scroll or pinch to zoom, double-click a part to zoom to it, overview bar.
- Playback with Space; "Preview fades" plays parts with the export fades and loudness correction.
- Per-part EBU R128 analysis (parts < 3 s get no short-term/LRA) and recommendations per purpose (YouTube, Spotify, Apple, broadcast…) and content type (music / speech). Targets are read from LUFS Meter's profiles.json if it exists.
- Compare parts (integrated, short-term overlay, table, advice) and per-part spectra.
- Export: WAV (default) / FLAC / MP3 (needs `brew install lame`), source bit depth and sample rate by default, optional high-quality resampling, fades (default 500 ms in / 1500 ms out, S-curve / linear / logarithmic), numbered prefix and suffix, loudness correction (gain, peak-safe gain, gain + true-peak limiter; per part or common gain). Exports are re-measured and re-rendered until on target.

LoudnessKit is copied from LUFSMeter.
