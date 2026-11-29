# Test media: files to generate

These files can't be downloaded as they are. They are made from downloads in
[TEST_DOWNLOADS.md](TEST_DOWNLOADS.md) (numbers like D1 point at that list) or from your own file.
Hand this list to Claude together with the folder of downloads, and it makes every file below.
Upload the results the same way as the downloads.

## 0. Cut the downloads to clip length

Every download longer than its clip length in TEST_DOWNLOADS.md is cut from the start, with no
re-encoding: `ffmpeg -ss 0 -t <seconds> -i <source> -map 0 -c copy <file>`. That covers D1, D4, D9,
D14–D19, D22–D25, D27 and D32. D16 `seek.mp4` is a 120 s cut of D1's source.

## G1. `multi.mkv`: two audio tracks and two subtitles

- **Spec:** mkv, 1080p 24 fps H.264, 20 s, ~12 MB.
  - Audio 1: language `eng`. Audio 2: language `fra` (the same sound, copied).
  - Subtitle 1: SRT in English, language `eng`. Subtitle 2: SRT in Farsi, language `fas`.
- **Made from:** D1's source, plus two short SRT files.
- **Check:** `ffprobe` shows 1 video, 2 audio and 2 subtitle streams with those language tags.

## G2. `mpeg1.mpg`: real MPEG-1

- **Spec:** mpg, MPEG-1 video at 2 Mbps, MP2 audio, 20 s, ~5 MB.
- **Made from:** kickflip.mpg (bottom of TEST_DOWNLOADS.md), re-encoded:
  `ffmpeg -t 20 -i kickflip.mpg -c:v mpeg1video -b:v 2M -c:a mp2 mpeg1.mpg`
- **Check:** `ffprobe` shows `mpeg1video` and `mp2`.

## G3. `truncated.mkv`: a broken file

- **Spec:** the first 8 MB of a real mkv with the rest missing. The app must show a clear error and never hang.
- **Made from:** Sintel.2010.1080p.mkv (D27's source):
  `head -c 8000000 Sintel.2010.1080p.mkv > truncated.mkv`
- **Check:** the file is exactly 8,000,000 bytes.

## G4. `subs_all.mkv`: every subtitle type in one file

- **Spec:** mkv, 20 s of D1 (1080p H.264 + AAC), ~15 MB, with five subtitle tracks, each with its title set:

  | Title | Type | Taken from |
  |---|---|---|
  | `SRT` | plain text, English | written for the clip |
  | `ASS-Farsi` | styled ASS in Farsi (font, colour, position) | written for the clip; Vazirmatn font attached to the mkv |
  | `PGS` | Blu-ray picture subtitles | track copied from D28 `pgs.mkv` |
  | `VobSub` | DVD picture subtitles | track copied from D29 `vobsub.mkv` |
  | `Forced` | SRT, English, "forced" flag on | written for the clip |

- **Check:** `ffprobe` shows 5 subtitle streams with these titles, the `Forced` one has `forced=1`, and a `ttf` attachment.
- **Note:** D28/D29 are 1 s long, so their subtitles show only in the first second.

## G5. `4k_dv7_atmos.mkv`: cut from your 20 GB file

- **Spec:** mkv, 4K HEVC 10-bit, Dolby Vision profile 7 + HDR10, TrueHD Atmos 7.1 + AC-3 5.1, PGS subtitles, chapters, 80–100 Mbps.
  Cut to **about 15 minutes, ~10 GB**, keeping every track:
  `ffmpeg -ss 0 -t 900 -i <your file> -map 0 -c copy 4k_dv7_atmos.mkv`
- **Made from:** your own file.
- **Check:** `ffprobe` still shows the Dolby Vision side data, both audio tracks and the PGS track. The test reads only ~50 MB of it per round.
