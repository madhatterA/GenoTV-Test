# Cloudflare R2 test media

The test app plays clips from the public R2 bucket under `test_media/`.
The build script accepts `R2_PUBLIC_URL` to point at a different R2 bucket.
The [clip manifest](../tool/test_clips/clips.json) records the full URLs.

| Test key | R2 object |
| --- | --- |
| `h264` | `test_media/01_h264_1920x804_8bit_aac.mp4` |
| `aac` | `test_media/01_h264_1920x804_8bit_aac.mp4` |
| `hevc` | `test_media/02_hevc10_720p_aac_candidate.mp4` |
| `h264_hi10` | `test_media/03_h264_hi10_320x180_aac.mp4` |
| `hdr10` | `test_media/04_hdr10_4k60_hevc10_aac.mp4` |
| `hdr10plus` | `test_media/05_hdr10plus_4k_hevc10.mp4` |
| `hlg` | `test_media/06_hlg_1080p_hevc10_aac.mp4` |
| `dv5` | `test_media/07_dv5_1080p60_hevc10.mp4` |
| `dv81` | `test_media/08_dv81_1080p60_hevc10.mp4` |
| `dv84_iphone` | `test_media/09b_dv84_4k60_hevc10_iphone13_interleaved.mp4` |
| `dv9` | `test_media/10_dv9_1080p60_avc.mp4` |
| `dv10_av1` | `test_media/11_dv10_4k30_av1.mp4` |
| `av1` | `test_media/12_av1_320x180_10bit.mp4` |
| `vp9` | `test_media/13_vp9p2_240p_10bit.webm` |
| `uhd_5994` | `test_media/14_h264_4k5994_he_aac_candidate.mp4` |
| `low_240p` | `test_media/15_h264_240p25_aac.mp4` |
| `seek` | `test_media/16_h264_1920x804_seek_source_copy.mp4` |
| `ac3` | `test_media/17_mpeg2_1080i_ac3_51.mkv` |
| `mpeg2_1080i` | `test_media/17_mpeg2_1080i_ac3_51.mkv` |
| `eac3` | `test_media/18_hdr10_hevc10_eac3_atmos.mkv` |
| `dts` | `test_media/19_vc1_1080p_dts_hra_51.mkv` |
| `dtshd_ma` | `test_media/20_dts_hd_ma_71.mkv` |
| `dtsx` | `test_media/21_dtsx_71.mkv` |
| `truehd_atmos` | `test_media/22_h264_1080i_truehd_atmos.m2ts` |
| `truehd_vc1` | `test_media/23_vc1_1080p_truehd_51.mkv` |
| `mov_mp3` | `test_media/24_h264_720p_mp3.mov` |
| `tos` | `test_media/25_h264_aac_candidate_1920x800.mov` |
| `farsi_srt` | `test_media/26_farsi_srt.srt` |
| `sintel_mkv` | `test_media/27_h264_1080p_ac3_51_subs.mkv` |
| `pgs` | `test_media/28_h264_pgs_subs.mkv` |
| `vobsub` | `test_media/29_h264_vobsub.mkv` |
| `ass` | `test_media/30_h264_ass_subs.mkv` |
| `cea608` | `test_media/31_h264_cea608_360p.mp4` |
| `h264_1080i25` | `test_media/32_h264_1080i25_mp2.mkv` |
| `cutoff_source` | `test_media/32_h264_1080i25_mp2.mkv` |
| `xvid_avi` | `test_media/33_xvid_800x450_noaudio.avi` |
| `player` | `test_media/37_h264_1080p_2audio_10subs_5min.mkv` |

P16 remains in the journey report as not run because the catalog has no torrent fixture.
