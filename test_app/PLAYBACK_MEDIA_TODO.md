# TODO: real test clips for the in-app playback checks

The **Playback engine** stage of the in-app Test page (section P, `lib/journey/steps_p_engine.dart`)
plays real files through the app's own Play link page and reads mpv's properties back. The clip
addresses live in one file, `lib/journey/media_sources.dart`. Every address there is a placeholder
on `example.org`, so these checks report **NOT RUN** ("test clip not set yet") until real public
sources are filled in. Nothing else needs to change: replace each URL, rebuild the Test app, run.

Each clip must be a direct link (HTTP/HTTPS, byte ranges allowed) and should be short (5–30 s,
except `seek`).

| Key | What the file must be | Used by |
|---|---|---|
| `h264` | MP4, 8-bit H.264 video (yuv420p), any audio | P4, P7 |
| `hevc` | MP4, 8-bit HEVC video (tag `hvc1`) | P5, P8 |
| `h264_hi10` | MKV, H.264 **High 10** (yuv420p10) — no hardware decoder takes it | P6 |
| `hdr10` | MKV, 10-bit HEVC **HDR10**: PQ transfer, BT.2020 primaries | P9 |
| `aac` | MKV or MP4, **stereo AAC** audio at 44.1 kHz | P10-aac, P11 |
| `ac3` | MKV, **5.1 AC-3** audio | P10-ac3 |
| `eac3` | MKV, **5.1 E-AC-3** audio | P10-eac3 |
| `dts` | MKV, **5.1 DTS** audio | P10-dts |
| `multi` | MKV with **two audio tracks and two subtitle tracks** (text) | P12 |
| `subs` | MKV with subtitle tracks titled exactly **`SRT`**, **`ASS-Farsi`** (Farsi text) and **`PGS`** | P13 |
| `seek` | MP4, **60 s or longer**, served with byte ranges | P14 |
| `hls` | an **HLS** `.m3u8` playlist | P15 |
| `torrent` | a **magnet link** to a small, well-seeded public torrent of a video | P16 |

Notes
- `subs`: ffmpeg cannot write PGS, so this one has to be an existing file (or made with a
  Blu-ray subtitle tool). Track titles are matched exactly.
- The checks expect each OS's own hardware decoder (Android `mediacodec`, Apple `videotoolbox`,
  Windows `d3d11va-copy`) and audio output (`audiotrack`, `audiounit`, `coreaudio`, `wasapi`);
  see the tables at the top of `steps_p_engine.dart`.
- The computer-driven device tests in `integration_test/` (run with `tool/device_tests/run.py`)
  still make their own clips with ffmpeg and are unaffected.
