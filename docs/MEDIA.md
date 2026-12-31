# Media: winegstreamer on FFmpeg, VideoToolbox and AudioToolbox

Upstream Wine implements the unix side of `winegstreamer.dll` with GStreamer,
which does not exist on iOS. Without it `winegstreamer.dll` cannot load, and
these things that Windows programs use every day have no decoder:

- the Windows WMA decoder MFT/DMO (`CLSID_CWMADecMediaObject` in `wmadmod.dll`,
  which forwards to `CLSID_wg_wma_decoder` in winegstreamer). FAudio asks COM
  for it for every xWMA/XMA voice; without it the compressed bytes reached the
  mixer as PCM, which sounds like loud static;
- quartz's MPEG-I and "GStreamer" splitters (DirectShow MP3/WAV playback);
- Media Foundation's fallback media source (MP4/MOV video through the source
  resolver);
- the Windows Media Format reader (`wm_reader.c` behind `wmvcore`'s
  `WMCreateSyncReader`, and DirectShow's WM ASF Reader on top of it), which
  plays WMV/WMA (ASF) files;
- the WMVideo Decoder DMO and MFT (`CLSID_CWMVDecMediaObject`, Wine's
  `wmv_decoder_create()` in `dlls/winegstreamer/video_decoder.c`), which a
  DirectShow graph or a Media Foundation pipeline uses to decode compressed
  Windows Media video. Sabbat of the Witch's `krmovie.dll` reads compressed
  WMV3 samples from `IWMSyncReader` and decodes them with it; without it the
  DMO could not even be created and the cutscenes were a white screen.

This port supplies that unix side in `libntdll_unix.a`, bound by name in
`load_builtin_unixlib()` (`build/ntdll-unix/virtual_ios.c`).

**32-bit (WoW64) and 64-bit (ARM64EC) processes both get it.** The ARM64EC
farm ships `winegstreamer.dll` and `wmadmod.dll`, so an x64 program's xWMA
voices (XAudio2/FAudio's WMA decoder DMO) decode instead of playing silence.
A 64-bit process gets the transforms only (WMA, WMV, H.264 and AAC): its
`wg_parser` (quartz / Media Foundation source) is refused as before unless
`MADEIRA_WG_64BIT=1`.
`MADEIRA_WG_64BIT=0` gives 64-bit processes the generic stub table again.

## Pieces

| File | What it is |
|---|---|
| `build/ntdll-unix/winegstreamer_unixlib_ios.c` | Both unix call tables (entry for entry with `dlls/winegstreamer/unixlib.h`), the wow64 thunks, and the `wg_transform` subset `wma_decoder.c` uses, on libavcodec: WMA v1/v2/Pro/Lossless and XMA1/2. The two files below add the video decoders and AAC; other transforms are refused at create, and `wg_muxer` returns `STATUS_NOT_IMPLEMENTED`. (Wine's resampler, colour converter and video processor no longer come through here: since Wine 11.22 they are PE code in `resampledmo.dll`, `colorcnv.dll` and `msvproc.dll`.) |
| `build/ntdll-unix/wg_transform_avc_ios.c` | `#include`d by the file above: the H.264 and AAC decoder transforms, on VideoToolbox and AudioToolbox. |
| `build/ntdll-unix/wg_transform_wmv_ios.c` | Likewise: the WMV decoder transform behind the WMVideo Decoder DMO/MFT (WMV1, WMV2, WMV3, WMVA, WVC1), on libavcodec; see below. |
| `build/ntdll-unix/wg_parser_av_ios.c` | The `wg_parser` core, `#include`d by the file above: the PE read thread's pull protocol as an AVIOContext, libavformat demux (mp3, wav, mov; asf, mpeg, mpegvideo), MPEG audio / PCM / WMA decode through libavcodec + libswresample, Windows Media, MS-MPEG4 and MPEG-1/2 video decoded in software by libavcodec (soft-video), a packet queue with back-pressure, B-frame reordering, keyframe seek with exact trim, and conversion (`mav_convert_picture`, which the WMV transform uses too) to the formats `quartz_parser.c`, `media_source.c` and `wm_reader.c` ask for: NV12, I420, YV12, YUY2, UYVY, YVYU, BGRx, BGRA, RGBA, 24-bit BGR (the WM reader's default, bottom-up), RGB565 and RGB555. |
| `build/ntdll-unix/wg_parser_apple_ios.c` | H.264/HEVC on VideoToolbox (NV12 out) and AAC on an AudioToolbox AudioConverter (float PCM out). Its own translation unit with no Wine or FFmpeg header. |
| `build/ntdll-unix/wg_parser_backend_ios.h` | The contract between the core and a decoder backend; plain C types only, so the host test can supply stub backends. |
| `build/ffmpeg/build.sh` | FFmpeg 7.1.5, pinned by SHA-256, LGPL-only configuration. |

FFmpeg is built with no H.264, HEVC or AAC decoder or parser: those streams go
to the platform decoders. See `THIRD-PARTY-NOTICES.md` for the exact component
list and its licence.

**The WM reader's files (ASF).** The streams of an ASF are described to
`wm_reader.c` by their own `wg_format` codec formats: WMV1/WMV2/WMV3/WMVA/WVC1
video, and WMA audio with its version, block alignment and codec data, so a
game that reads the file's profile through `IWMProfile` sees the real stream
types. MS-MPEG4 has no `wg_format`, and its decoded format stands in.

**Compressed samples from the WM reader.** An application can ask the WM
reader (`IWMSyncReader::SetReadStreamSamples`) for a stream's compressed
samples and decode them itself. KiriKiri's movie plugin (`krmovie.dll`) does
this for both streams of a WMV and feeds them to the WMV and WMA decoder DMOs
(Sabbat of the Witch's video CGs). The reader then opens a compressed-output
parser, which:
- exposes an ASF's streams as the decoding one does (the reader needs the same
  count);
- reports the codec format of its WMA, WMV1/2/3, WMVA and WVC1 streams as the
  current format and, once they are enabled with it, hands out the demuxer's
  packets as they are: the file's bytes, keyframe flags (`delta`) and
  timestamps;
- starts the video at a keyframe after a seek;
- decodes a stream that is enabled with a raw format as usual (MS-MPEG4, which
  has no `wg_format`, always is).

Wine's reader (in the wine submodule) chooses compressed or decoded per
stream, and goes back to the previous parser when a reinit fails. Each
compressed stream logs `first compressed packet delivered` once.
`MADEIRA_WG_COMPRESSED=0` refuses compressed output for an ASF again.

**The WMV decoder (`wg_transform`).** `video_decoder.c` probes a WMV3
1920x1080 to I420 transform without codec private data when the DMO is
created (`check_video_transform_support`), and libavcodec cannot open `wmv3`
or `vc1` without it. So a create whose input type has no codec private data
succeeds with the decoder closed and logs `[decoder not open: ...]`; frames
pushed into such a transform are dropped and logged. A sequence header that
libavcodec refuses refuses the create. As in upstream's GStreamer
`wg_transform.c`, `push_data` only queues the compressed frame (at most
`input_queue_length` + 1, then `MF_E_NOTACCEPTING`) and `read_data` decodes
until a picture comes out. Nothing ready is `MF_E_TRANSFORM_NEED_MORE_INPUT`,
which the DMO turns into `S_FALSE`. A picture is never split, so
`WG_SAMPLE_FLAG_INCOMPLETE` (on which Wine's DMO wrapper calls
`ProcessOutput` again) is never set. Output formats: NV12, YV12, I420/IYUV,
YUY2, UYVY, YVYU, RGB32, ARGB32, ABGR32, RGB24, RGB565 and RGB555, top-down
or bottom-up. The frame is laid out as upstream's does it (4-byte aligned
rows, NV12 at 2) with `MFVideoFlag_BottomUpLinearRep` saying which way up, or
at the stride of the caller's 2D buffer, whose sign then says it. An aperture
smaller than the frame is where the picture goes. A picture is not scaled: a
different size is cropped or padded with black, unless the caller allowed a
format change (WMV callers never do). Each picture is a sync point and keeps
the time and duration of the sample it was coded in, flagged
`WG_SAMPLE_FLAG_PRESERVE_TIMESTAMPS`. Limits: WMV3 and VC-1 are checked by
codec-id plumbing only, because FFmpeg cannot encode them. The DMO never
drains, so a picture the decoder holds back (WMV3 with B-frames) is lost at
the end of a stream, as with GStreamer.

**One demuxer, several readers: back-pressure.** Quartz reads each stream on
its own thread (Media Foundation's source does not; see decode-ahead below); a
packet read for another stream is queued for it. A stream whose reader falls behind (a video decoded slower
than real time) used to lose packets once its queue passed 16,384 packets or
64 MB, which breaks every picture up to the next keyframe. Now, once a queue
passes 1,024 packets or 16 MB while another thread reads that stream, the
reader that demuxes for it waits (without the parser lock, which the other
reader needs) until the queue has drained to three quarters of that. A stream
that is not read for 5 s is marked unread and queued without waiting (dropped
past the old hard limits, as before) until it is read again; one thread
reading both streams (the earliest-buffer mode) never waits for itself; a
seek, a disable or disconnect wakes a waiting reader.

**Decode-ahead.** Wine's media source asks for every stream's samples on one
work-queue thread (a standard work queue has one thread), and so does the WM
reader reading the earliest buffer. Decoded on demand, each picture held that
thread. Senren Banka's 1080p WMV needs about 20 ms a picture in software, so
the audio request behind it was late, and the audio renderer ran short for 6
to 17% of each 10 s (`[ios_audio] ... client wrote 8.33 s of audio in 10.01 s`).
GStreamer decodes in streaming threads of its own. Here each decoded video
stream gets a worker at its first request:
- it keeps up to three pictures ready, and a request pops one;
- it demuxes under the parser lock like any reader;
- it decodes and converts without that lock, so the audio request is
  answered meanwhile;
- a seek, a new format or a disconnect waits for the picture the worker is
  on, and it starts no new one until they are done.

Each such stream logs `decoding ahead on a thread of its own` once.
It is off unless a game's settings hold `env.MADEIRA_WG_VIDEO_AHEAD = 1`.

**The video renderer on DXMT.** A Media Foundation movie reaches the EVR
through Wine's sample copier and the EVR mixer, both on Direct3D 9 surfaces
that Wine's DXVA2 creates. Three of Wine's choices only worked on wined3d,
which is lenient where native d3d9 and DXMT are not. The wine submodule has a
fix for each. The first two change what every game on this path gets, so they
are off until a game's config turns them on:
- **A black picture.** `CreateSurface` made every surface an offscreen plain
  surface. The mixer's targets are the size of the video window (Senren
  Banka: 1920x1080 into 2360x1328), and `StretchRect` does not stretch into a
  surface that is not a render target, so the mixer left only its black
  background. With `env.MADEIRA_DXVA2_RENDER_TARGET = 1`,
  `DXVA2_VideoProcessorRenderTarget` surfaces are lockable render targets, and
  a scaled blit is filtered (`D3DTEXF_LINEAR`). The log says so once.
- **A GPU wait per frame.** The copier's `ContiguousCopyFrom` locked its
  target without flags, so DXMT read the surface back first and waited for
  the GPU: 9 to 12 ms per frame (`[d9-drain] ... avg-us=9300`), on the
  session thread that also feeds the audio. With
  `env.MADEIRA_MF_DISCARD_COPY = 1` it locks with `D3DLOCK_DISCARD`, since it
  overwrites every byte.
- **A renderer dropped without a word.** When the EVR's sample allocator
  could not be initialized, the session lost the renderer's output node and
  every node after it, still reported that playback started, and never asked
  for a sample. It now keeps the node and logs the failure
  (`env.MADEIRA_MF_KEEP_NODE = 0` turns that off).

The 32-bit EVR takes NV12, the default native format, but DXMT's 32-bit d3d9 has no NV12
surface for its allocator (`MADEIRA_MF_SYSMEM_FALLBACK` covers Direct3D 11
only). A 32-bit game that plays its movie through a media session and the EVR
therefore needs `env.MADEIRA_WG_VIDEO_FORMAT = rgb32` as well. Senren Banka
needs all three lines, and its recommended settings have them, with decode-ahead.

WARRIORS OROCHI 3 Ultimate (64-bit) explicitly requests NV12 from the source
reader. Changing the decoder output to RGB32 does not override that request.
Its recommended settings enable `MADEIRA_WG_64BIT` and `MADEIRA_D3D9_NV12`.
The latter lets the reader allocate NV12 surfaces and the processor allocate a
YUY2 software target. DXVA2 can then copy a full frame into a same-size
X8R8G8B8 render target and the game can open it on Direct3D 11. The two
devices share the Metal texture within the process and track their commands
separately. The conversion assumes limited-range BT.709. Scaling, partial
frames, cross-process sharing and the 32-bit route are outside this path.

The PE half of winegstreamer is Wine's but for `wm_reader.c` (above). Wine's configure
disables the module when GStreamer is missing, so a PE build tree has to be
configured with `--enable-winegstreamer` (`build/wine-pe/build-ntdll.sh` does
this for the arm64ec tree) and only the PE target is built. A 32-bit
(i386) build tree needs the same flag and must not skip `winegstreamer.dll`;
the 32-bit processes that use this unix side get their `winegstreamer.dll`
and `wmadmod.dll` from that tree.

## Switches

Environment variables (`env.NAME = value` in `madeira.cfg`):

| Variable | Default | Effect |
|---|---|---|
| `MADEIRA_MF_CPU_VIDEO` | off | `1`: default to the 64-bit parser, ARGB32 video and the DXMT CPU-backed sample fallback. Nonempty individual settings below take precedence. |
| `MADEIRA_WG_64BIT` | transforms only | `0`: 64-bit processes get the stub table again; `1`: their `wg_parser` too (see above). |
| `MADEIRA_WG_PARSER` | on | `0`: `wg_parser_create` returns `STATUS_NOT_IMPLEMENTED` again, as before this series; quartz and the MF source then fail the way they did. The WMA decoder is unaffected. |
| `MADEIRA_WG_VIDEO` | on | `0`: MP3/WAV only; an MP4/MOV or an ASF/MPEG file is refused at connect. |
| `MADEIRA_WG_SOFT_VIDEO` | on | `0`: ASF (WMV/WMA) and MPEG-1/2 files are refused at connect. |
| `MADEIRA_WG_WMV_TRANSFORM` | on | `0`: every video `wg_transform` but H.264's is refused at create again, so the WMVideo Decoder DMO/MFT cannot be created, as before. Read once per process. WMA is unaffected. |
| `MADEIRA_WG_COMPRESSED` | on | `0`: a compressed-output parser refuses an ASF, as before: the WM reader's compressed samples are not available (see above). |
| `MADEIRA_WG_VIDEO_AHEAD` | off | `1`: each video stream decodes ahead on a thread of its own (see above). Without it video is decoded on the thread that asks for it, and a Media Foundation movie's audio waits behind each picture. |
| `MADEIRA_WG_BACKPRESSURE` | on | `0`: a stream that is read too slowly drops packets at the hard limits, as before, and nothing waits (see above). |
| `MADEIRA_D3D9_NV12` | `0` | Enable 64-bit DXVA2 video surfaces and same-process D3D9Ex to D3D11 video sharing. Independent of `MADEIRA_NV12`, the Direct3D 11 NV12 option. |
| `MADEIRA_DXVA2_RENDER_TARGET` | `0` | `1`: DXVA2's video processor targets are render targets and a scaled blit is filtered, for a movie that plays as a black window with sound (see above). |
| `MADEIRA_WG_VIDEO_FORMAT` | `nv12` | Native format a video stream reports: `nv12`, `i420`, `yv12`, `yuy2`, `rgb32`, `argb32` or `abgr32`. |
| `MADEIRA_D3D11_NO_VIDEO_DEVICE` | off (unless CPU video is selected) | `1`: refuse only D3D11 devices requested with VIDEO_SUPPORT; ordinary rendering still uses Metal. `0`: keep the video device. |
| `MADEIRA_WMA_SEARCH` | on | `0`: keep the WMA v1/v2 decoder at the bit rate and flags it opened with; no search over other candidates when a bit-reservoir stream fails. A packet that fails is concealed with silence of its length and the next one is decoded as usual. (An xWMA stream still opens at the rate libavformat's xWMA table normalises to.) |
| `MADEIRA_WMA_DUMP` | off | Set: write each WMA decoder's input to `wma-dump-<n>.bin` in the Documents folder, for reproducing a decode failure on a host. |

Set the compatibility option in a game's own config when its Media Foundation
client needs CPU-backed samples. For example, use
`env.MADEIRA_MF_CPU_VIDEO = 1` and, if needed,
`env.MADEIRA_WG_VIDEO_FORMAT = nv12` to override only the format.
The launch bridge expands the option before Wine starts; it does not replace
the existing individual settings or change the default for other games.

Log tags: `[wma]` for the WMA decoder, `[wmv]` for the WMV decoder (one line
per create and per destroy, refusals with their reason), `[wg-parser]` for the
parser. All are rate-limited per process (`MADEIRA_DIAG=1` lifts the `[wma]`
and `[wmv]` caps). Each parser stream logs `stream N: first picture delivered`
(or `first audio buffer delivered`) once, so a log shows whether any sample
was ever asked for.

## Tests

- `tests/host/check-wg-parser.py` (Linux): source checks on the call
  tables, wow64 thunks, kill switches, FFmpeg configuration and app link; then
  builds a host FFmpeg from the same tarball and runs the parser core under
  ASan/UBSan against MP3, MPEG layer II, WAV and synthetic MP4 (stub video and
  AAC backends); then, built with small queue limits, the back-pressure cases
  (a slow video reader loses nothing, while the same build without
  back-pressure drops pictures; an unread stream holds the other reader once;
  one thread reading both never waits; disconnect wakes a waiting reader).
  Decode-ahead: with a stub decoder that takes 20 ms a picture and one thread
  asking for both streams at 30 fps (the media source's way), a video request
  takes 0.0 ms instead of 21; every picture still comes in order, the audio
  has no gaps, a seek lands exactly, and a disconnect mid-decode is clean.
  The threaded cases run again under ThreadSanitizer.
- `tests/host/check-wg-parser-asf.py` (Linux): synthesises WMV7, WMV8 and
  MS-MPEG4 v3 files with WMA2 audio and checks, against an independent
  libavcodec decode, every picture bit-exact, the WM reader's way of reading,
  every format after a keyframe seek, a WMV3 stream of garbage, and the
  back-pressure cases on the software decoder. Compressed output: every
  packet against an independent demux of the same file; compressed video with
  decoded audio; a seek starting at a keyframe; back to decoded pictures;
  MS-MPEG4 refused compressed; `MADEIRA_WG_COMPRESSED=0`. Every case runs
  again under ThreadSanitizer with video decoded ahead. WMV9/VC-1 streams
  are not covered: FFmpeg cannot encode them.
- `tests/host/check-wmv-transform.py` (Linux or macOS, needs a configured
  Wine tree): source checks on the transform entries, the switch, and the
  facts of the Wine pin the transform relies on. Then it compiles the
  production file under ASan/UBSan and drives WMV7 and WMV8 streams through
  both call tables: every picture bit-exact against libavcodec, every output
  format in both orientations at the default layout and at a 2D buffer's
  stride of either sign, apertures, timestamps, the queue limit, drain,
  flush, `set_output_type`, Wine's DMO-wrapper loop, two threads, refusals,
  the wow64 thunks, WMA through the same entries, and
  `MADEIRA_WG_WMV_TRANSFORM=0`. WMV3/WVC1/WMVA are covered by codec-id
  plumbing only.
- `tests/host/check-mf-video-render.py`: source checks on the path a Media
  Foundation movie takes to the screen: DXMT's StretchRect rule and its
  discard lock; Wine's DXVA2 render targets and filtered scaling; mfplat's
  discard copy; the allocators that ask for
  `DXVA2_VideoProcessorRenderTarget`; and the one-thread work queue that makes
  decode-ahead necessary.
- `tests/host/check-wma-decoder.py` (Linux or macOS, needs a configured
  Wine tree for the generated headers): compiles the production
  `winegstreamer_unixlib_ios.c` under ASan/UBSan against a host FFmpeg built
  from the tracked tarball, encodes WMA v1 and v2 streams (a 440 Hz tone) with
  FFmpeg's own encoders at several rates and channel counts, drives them
  through the `wg_transform` entries the way `wma_decoder.c` does, to s16 and
  to float, with the parameter search on and off, and requires audio with the
  right level and fundamental back. Also checks that 64-bit callers keep the
  stub table by default. Bit-reservoir (superframe) streams are not covered:
  FFmpeg cannot encode them.
- `tests/x86/wma-x86.c` (`build-wma-test.sh`): a 32-bit program that
  reaches the WMA decoder exactly as FAudio does and checks that the decoded
  PCM has the 440 Hz fundamental it was encoded from. Exit 62 pass, 63 decode
  failed, 64 class not registered, 65 watchdog.
