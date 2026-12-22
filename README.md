# soundproc

Native D audio analysis, DSP, codec I/O, lock-free safe file renaming, and Windows WASAPI capture/playback built on `audio-formats` and `tgc`.

## Features

- **`@nogc nothrow` SPL & waveform analysis (`soundproc.analysis`):**
  - Full-duration or fixed-time-slice peak/RMS/dBFS envelopes (`computeSplEnvelope`).
  - Multi-LOD `WaveformPyramid` with binary `.wfcache` serialization keyed by file size + mtime.
  - Lock-free `RollingLevelRing` for live recording level traces.
- **`@nogc nothrow` DSP (`soundproc.dsp`):**
  - DC offset removal, peak normalization, gain (dB), mono mixdown, linear resampling (incl. `0.5x`–`2.0x` variable speed), silence detection & trimming.
- **Zero-lock Audio I/O (`soundproc.io`, `soundproc.mf_codec`):**
  - Decodes `.wav`, `.flac`, `.ogg`, `.mp3`, `.qoa` via `audio-formats` (pure D, in-memory buffer so handles close immediately).
  - Decodes and encodes `.m4a` (AAC) natively on Windows via Media Foundation (`IMFSourceReader` / `IMFSinkWriter`) with zero external `ffmpeg` dependency.
  - `safeRenameAudioFile` performs atomic rename with retry-backoff on transient indexer locks and moves `.markers.json` / `.wfcache` sidecars together.
- **WASAPI Capture & Playback (`soundproc.wasapi`, `soundproc.engine`):**
  - Enumerate active input/output endpoints, record live to WAV or M4A with real-time SPL meter updates, and play/pause/seek at `0.5x`–`2.0x` speed straight from decoded memory (zero idle file lock).
  - Clean headless/POSIX stubs for cross-platform `dub test`.

## Usage

Add to `dub.sdl`:

```sdl
dependency "soundproc" version="~>0.1.0"
```

```d
import soundproc;
```

## License

BSL-1.0 — see [`LICENSE`](LICENSE).
