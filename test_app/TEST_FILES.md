# Test fixture inventory

These are target playback scenarios. See the [R2 fixture catalog](TEST_MEDIA_LINKS.md)
for the actual files and the keys enabled in this build. A dash marks an
example without a dedicated fixture.

| # | File | Specs | `media_sources.dart` |
|---|---|---|---|
| 1 | `4k_dv7_atmos.mkv` | 4K, HEVC 10-bit, **Dolby Vision profile 7** + HDR10, **TrueHD Atmos 7.1** + AC-3 5.1 track, PGS subtitles, chapters, **80–100 Mbps, 20 GB or more** (big-file cache and far seeks) | — |
| 2 | `4k_dv5_eac3atmos.mp4` | 4K, HEVC 10-bit, **Dolby Vision profile 5** (no fallback), **E-AC-3 Atmos 5.1**, ~20 Mbps, streaming style | `eac3` |
| 3 | `4k_hdr10_dts.mkv` | 4K, HEVC 10-bit, **HDR10** (PQ, BT.2020), **DTS-HD MA 7.1** with DTS core | `hdr10`, `dts` |
| 4 | `iphone_dv84_hlg.mov` | iPhone recording: 4K 60 fps, **Dolby Vision 8.4 / HLG**, **variable frame rate**, **vertical 9:16**, AAC, MOV | — |
| 5 | `1080p_x265_ac3.mkv` | 1080p **23.976 fps**, **HEVC 8-bit**, BT.709, ~8 Mbps, **AC-3 5.1** | `hevc`, `ac3` |
| 6 | `1080p_h264_aac.mp4` | 1080p **24 fps**, **H.264 8-bit**, BT.709, **AAC stereo 44.1 kHz**, faststart | `h264`, `aac` |
| 7 | `1080p_h264_hi10.mkv` | 1080p **H.264 High 10** (no hardware decoder: must fall back to software), AAC | `h264_hi10` |
| 8 | `4k_av1_opus.mkv` | 4K **AV1 10-bit** HDR10, **Opus 5.1** | — |
| 9 | `1080p_vp9.webm` | 1080p **VP9**, Opus stereo, **WebM** | — |
| 10 | `multi_track.mkv` | 1080p **59.94 fps**, **2.39:1 ultrawide**, **2 audio tracks** (Farsi, English) + **2 text subtitles**, chapters, Farsi title metadata | `player` |
| 11 | `subs_all.mkv` | Subtitle tracks titled **`SRT`**, **`ASS-Farsi`** (styled, attached Farsi font), **`PGS`**, plus **VobSub** and a **forced** track | `player` |
| 12 | `movie.fa.srt` | External subtitle for #6 in **Windows-1256** (old Farsi encoding), Farsi mixed with English and numbers | — |
| 13 | `long_3h.mp4` | 1080p H.264, **3 hours**, served with byte ranges (seek accuracy, timeline) | `seek` |
| 14 | `240p_low.mp4` | **240p**, H.264, **under 300 kbps**, **mono**, **25 fps** | — |
| 16 | `xvid.avi` | **Xvid / MPEG-4 Part 2**, **MP3**, **AVI** | — |
| 17 | `1080i_broadcast.ts` | **1080i 50**, H.264, **MPEG-TS**, AC-3, **CEA-608 closed captions** | — |
| 18 | `truncated.mkv` | Broken: cut off halfway. Must show a clear error, never hang (make with ffmpeg + `head`) | — |
| 19 | **HLS adaptive stream** | `.m3u8` with 240p–1080p qualities, **2 audio languages**, **WebVTT** subtitles (e.g. Apple's public HLS examples) | — |
| 20 | **Magnet link, multi-file torrent** | Public-domain, well seeded, several video files (e.g. Blender's Sintel / Big Buck Bunny torrents) | — |

The error and byte-range scenarios generate local responses at runtime.
