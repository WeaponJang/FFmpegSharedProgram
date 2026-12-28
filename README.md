# FFmpegSharedLibraries

GitHub Actions workflows for building FFmpeg shared-library runtimes and static development SDKs, with software encoding, subtitle decoding and libass rendering, `libuavs3d` enabled, and `libdavs2` (from `davs2-10bit`) enabled in GPL builds.

## Outputs
- `windows-latest`: win64 `.dll` and `.exe`

Each runtime contains seven FFmpeg shared libraries. libass is linked statically into libavfilter, which also exports its public API; no separate libass runtime file is needed.

- `libuavs3d` is always built from source as a static dependency and linked into FFmpeg.
- `libdavs2` (`davs2-10bit`) is built from source and linked statically when `license_flavor=gpl`. 
- Runtime artifacts do not include separate `libuavs3d`/`libdavs2` dynamic libraries.
- libass, FreeType, HarfBuzz, FriBidi and libunibreak are linked statically into libavfilter. These dependencies do not add separate runtime libraries.
- The Windows runtimes enable D3D11VA and DXVA2 hardware decoding through Windows system APIs without additional runtime DLLs. win64 builds with MSYS2 MinGW64 GCC.

The build downloads third-party sources into the workflow temp work root (`$RUNNER_TEMP/ffmpeg-runtime-build` in GitHub Actions) and applies a small set of local patches across both `davs2-10bit` and FFmpeg:

- `patches/davs2-10bit/0001-enable-10bit-build-and-propagate-frame-packet-position.patch`
  - enables 10-bit `davs2-10bit` builds,
  - propagates decoder-side packet file position metadata through `libdavs2` output.
- `patches/davs2-10bit/0002-x86-build-avx-codepaths-as-dispatch-only.patch`
  - keeps generic `x86_64` objects on an SSE4.x baseline instead of compiling the whole library with `-mavx`,
  - builds AVX and AVX2 translation units separately so runtime CPUID dispatch stays compatible with both older and newer x86 devices.
- [`patches/davs2-10bit/0004-export-sequence-display-color-description.patch`](./patches/davs2-10bit/0004-export-sequence-display-color-description.patch)
  - reads AVS2 sequence-display range and color descriptions and returns the header belonging to each decoded frame.
- [`patches/davs2-10bit/0005-x86-10bit-motion-compensation.patch`](./patches/davs2-10bit/0005-x86-10bit-motion-compensation.patch)
  - enables GCC tree vectorization for the 10-bit motion-compensation translation unit on `x86_64` while keeping the generic SSE4.x baseline and the global `-fno-tree-vectorize` policy for every other object,
  - adds AVX2 luma and chroma interpolation kernels for 10-bit AVS2 and selects them through the existing runtime CPUID dispatch,
  - preserves the existing scalar motion-compensation fallback for CPUs without AVX2.
- [`patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch`](./patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch)
  - removes AVS2 pseudo start-code bits from the buffered bitstream before EOF decoding, matching the normal packet path and preventing tail-frame corruption when a stream ends without a sequence-end code

Reference pictures follow the upstream DPB lifetime rules. A zero `i_ref_count` only
means no active worker holds the picture; `b_refered_by_others` can still reserve it
for later frames. Recycling such pictures early corrupts valid long-reference GOPs.
The FFmpeg AVS2 reset patch recreates the native decoder on an explicit buffer
flush, clearing DPB/RPS state after seeks while keeping EOF draining separate.

- [`patches/ffmpeg/0001-avs-dra-runtime.patch`](./patches/ffmpeg/0001-avs-dra-runtime.patch)
  - vendors the existing native AVS+/DRA decoders and ports their integration to FFmpeg 9,
  - preserves the upstream 9.x CAVS parser's sequence-header parsing,
  - fixes CAVS packet provenance through asynchronous decoding and frame reordering,
  - outputs the last delayed CAVS reference picture when draining with its own packet timestamp, including when decoding restarts from a keyframe after a flush,
  - exports optional decoder-side byte positions for AVS+/AVS2/AVS3 without restoring the removed `AVFrame.pkt_pos` ABI member.

- [`patches/ffmpeg/0002-av3a-demux-probing.patch`](./patches/ffmpeg/0002-av3a-demux-probing.patch)
  - recognizes AV3A (Audio Vivid) in raw streams and MPEG-TS, including before program tables arrive,
  - reads audio parameters without an AV3A decoder SDK, with bounded probing and parser buffering.

- [`patches/ffmpeg/0003-av3a-container-remux.patch`](./patches/ffmpeg/0003-av3a-container-remux.patch)
  - adds AV3A MP4 configuration reading/writing, MPEG-TS signalling and raw-stream output,
  - preserves compressed packets without an AV3A decoder or encoder SDK.

- [`patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch`](./patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch)
  - maps AVS2 color identifiers to FFmpeg range, primaries, transfer and matrix fields, including BT.2020, PQ and HLG,
  - preserves container color information when the bitstream does not provide it; applied in GPL builds alongside the patched static davs2.

- [`patches/ffmpeg/0005-embed-libass-in-avfilter.patch`](./patches/ffmpeg/0005-embed-libass-in-avfilter.patch)
  - includes static libass objects in libavfilter and preserves exact public API exports on all three platforms,
  - uses `tools/embed_libass.sh` to prepare the objects and upstream API list before configuring FFmpeg.

- [`patches/ffmpeg/0006-av3a-stream-metadata.patch`](./patches/ffmpeg/0006-av3a-stream-metadata.patch)
  - exposes Audio Vivid content type, bed channel count/layout, object count and HOA order as stream metadata,
  - preserves codec channel accounting; a 7.1.4 bed with four objects still has 16 coded components.

See [`patches/ffmpeg/README.md`](./patches/ffmpeg/README.md) for source provenance,
position metadata, allocation behavior and the decoder-specific opaque contract.

## Hardware Decoding and Encoding

`tools/build_hwaccel_runtime.sh` prepares the pinned headers and static archives
and generates the FFmpeg options for each platform:

| Runtime | Decoding | Encoding |
| --- | --- | --- |
| Windows x64 | D3D11VA, DXVA2, NVDEC | NVENC, AMF, QSV, Media Foundation |

Each encoding API covers H.264, HEVC and AV1, except VideoToolbox, which covers
H.264, HEVC and ProRes. Whether a codec actually works depends on the GPU and its
driver, so applications should encode a short clip before offering an encoder. Do this
with a time limit, because a faulty driver can stop responding.

- Drivers and system media libraries are loaded at runtime. The packages do not
  contain them and still start on systems without them.
- NVIDIA codec headers 12.1.14.1 require driver 531.61 (Windows) or later.
  Newer headers would raise that requirement.
- Vendor-specific decoders that are only selectable by name are not registered;
  decoding uses the hardware acceleration of FFmpeg's own decoders.

`tools/verify_hardware.c` tests the GPU of the current machine without sample
files. It compares hardware-decoded pictures with software decoding and decodes
the output of every hardware encoder to compare it with the source.

## Software Encoding Support

The runtime also provides software encoders for future frame-accurate boundary
re-encoding and general conversion. Building an encoder into the runtime does not
add those export modes to the GUI or guarantee that newly encoded GOPs can be
spliced into every source bitstream.

| Use | Encoders |
| --- | --- |
| H.264 (GPL) | x264 with 8/10-bit YUV and interlaced support; RGB input through libx264rgb |
| HEVC (GPL) | x265 multilib, with 8/10/12-bit APIs in one static archive |
| Web video | VP8/VP9 through libvpx, including high-bit-depth VP9; AV1 through SVT-AV1 and libaom |
| MPEG video | Native MPEG-1, MPEG-2 and MPEG-4 Part 2 |
| Lossless and intermediate video | FFV1, HuffYUV/FFVHuff, Ut Video, ProRes, DNxHD/DNxHR and raw video |
| Video for AVI files | MS-MPEG4 v2/v3, WMV1/WMV2, Cinepak, DV, MagicYUV, CineForm and ZMBV |
| Compressed audio | AAC, AC-3/E-AC-3, MP2, MP3 through LAME, Opus, WMA v1/v2 and MS/IMA ADPCM |
| Lossless audio | FLAC, ALAC, WavPack, TTA and common integer/float PCM formats in both byte orders |
| Images and subtitles | MJPEG, BMP, TIFF, GIF, ASS, mov_text, SRT, WebVTT, DVB and DVD subtitles |

`tools/build_encoder_runtime.sh` builds pinned, SHA-256-checked static sources:

- x264: `b35605ace3ddf7c1a5d67a2eb553f034aef41d55` (GPL builds only).
- x265: 4.3 (GPL builds only).
- libvpx: 1.17.0; libaom: 3.15.3; SVT-AV1: 4.3.0.
- Opus: 1.6.1; LAME: 4.1.
- dav1d: 1.5.5, the preferred AV1 software decoder.
- zlib: 1.3.2, for TSCC, ZMBV, PNG and other zlib-based codecs and for compressed
  Matroska and MOV data. Its symbols carry a `z_` prefix so that a static consumer
  can link another zlib as well.

All three platform scripts consume the same generated FFmpeg encoder options
and check that every requested encoder is enabled before compilation.
The dependencies are linked into avcodec and do not add separately packaged
DLLs, dylibs or shared objects. Runtime manifests include the encoder list and
source versions. Existing dependency checks still reject unexpected dynamic
libraries. The x265 archive combines separately built 8/10/12-bit objects;
shipping only its 8-bit archive would silently lose high-bit-depth encoding.

The GPL runtimes retain their current GPL configuration. The optional LGPL
build path excludes x264/x265. No nonfree encoder SDK is introduced.

FFmpeg provides a VC-1/WMV3 decoder but no VC-1 encoder.

AVS/AVS2/AVS3 and Audio Vivid/DRA encoding are not included. The upstream xavs2
project still lists high-bit-depth and ARM optimization as incomplete work;
uavs3e requires a separate FFmpeg encoder integration and cross-platform
validation. Their decoder availability does not imply a matching encoder.
Dolby Vision preservation and HDR metadata handling during boundary re-encoding
also require application-side implementation and validation.

## Workflow Inputs

All build workflows are fixed to:

- `ffmpeg_version`: `9.0.2`
- `license_flavor`: `gpl`

Manual runs use `workflow_dispatch` without custom input fields.

Build scripts accept FFmpeg `9.0.x` only. Build concurrency defaults to at most
four jobs to limit peak compiler memory; set `BUILD_JOBS` to override it.

## FFmpeg 9 ABI

| Library | ABI major |
| --- | ---: |
| avutil | 61 |
| avcodec | 63 |
| avformat | 63 |
| avdevice | 63 |
| avfilter | 12 |
| swscale | 10 |
| swresample | 7 |

`libpostproc` was removed upstream and is no longer packaged. These libraries
require FFmpeg 9 bindings; applications using FFmpeg 7 bindings must migrate
before adopting this runtime.

## Subtitle Preview Support

FFmpeg provides text subtitle decoding (including MP4 mov_text, SRT, SSA/ASS and
WebVTT) and bitmap subtitle decoding (PGS, DVB and DVD), plus CEA-608 captions.
The `ass`, `mov_text`, `subrip` (SRT) and `webvtt` subtitle encoders are enabled
for text subtitle conversion during muxing. The `ass` and `subtitles` filters are enabled.

Applications can call the `ass_*` API exported by libavfilter to render SSA/ASS as transparent
bitmap overlays, including styling, animation and complex text shaping. Decoded
text subtitles can be passed to libass for the same preview path. PGS/DVB/DVD
subtitles already decode to bitmaps and should be composited by the application.
Container support depends on the subtitle codec carried by each track.


`tools/build_subtitle_runtime.sh` builds pinned, SHA-256-checked static sources.
The [libass Meson patch](./patches/libass/0001-meson-static-assembly.patch)
includes its separately compiled assembly objects in the installed archive.
`tools/embed_libass.sh` adds all libass objects to libavfilter and limits its
subtitle exports to upstream's `libass.sym` public API list. Font and shaping
implementation symbols remain internal. The runtime manifest records versions.

## Static development packages

Each workflow verifies and uploads two ZIPs as separate GitHub Actions
artifacts. The `-shared-` ZIP is the seven-library runtime. The `-static-` ZIP
contains the seven FFmpeg archives, their third-party static dependencies,
public FFmpeg/libass/disc headers, a build manifest and a relocatable
`ffmpeg-static` pkg-config module.


```sh
export PKG_CONFIG_LIBDIR=lib/pkgconfig
export PKG_CONFIG_PATH=
cc player.c $(pkg-config --static --cflags --libs ffmpeg-static) -o player
```

On Windows, use `gcc`/`clang` and `pkgconf` for this command, matching the
target's toolchain. 
The static package still uses platform system libraries and frameworks.

## Runtime Loading and Diagnostics

Load all seven libraries from one runtime package and directory. Subtitle
rendering uses the embedded libass API in libavfilter; do not load a separate
libass shared library.

Before using native structures, applications must check FFmpeg ABI majors against
the table above. Before rendering text subtitles, check
`ass_library_version() >= 0x01704000` within API major version 0 and every `ass_*`
entry point used by the application, resolving them from libavfilter. A matching
FFmpeg filename or ABI major alone does not guarantee subtitle support.

Report missing files, incompatible versions, missing entry points and loader
errors with the failing library path. Restore the complete matching runtime
package when these checks fail. Applications may keep ordinary preview available
when libavfilter loads successfully but lacks subtitle APIs, and report the
missing support when text subtitle rendering is requested.

## Verification

All workflows compile and run `tools/verify_runtime.c` against the **packaged**
runtime before uploading it. This checks loading, ABI majors and registration of
`cavs`, `libdra`, `libdavs2` and `libuavs3d` in the GPL builds, plus AV3A probing
and parsing without an audio decoder. AV3A MP4, TS and raw-stream round trips
also check codec configuration, packet boundaries and SHA-256 payload hashes.
Subtitle checks cover decoder/filter availability, actual mov_text decoding, and
libass output pixels with system fonts, animation, Unicode wrapping and seeking.
Encoder checks require the software encoder list, round-trip short synthetic
video through H.264, HEVC, MPEG-2, MS-MPEG4, WMV2, VP8/VP9 and AV1, and
encode/drain in-memory AAC, AC-3, MP2, MP3, Opus, FLAC, ADPCM and WMA audio. High-bit-depth checks include H.264 10-bit,
HEVC 10/12-bit and VP9/AV1 10-bit. H.264 and MPEG-2 also round-trip synthetic
1920x1080 interlaced video at 25 frames/50 fields per second with both top- and
bottom-field-first order, checking that decoded frames retain their scan type and field order.
No external samples or audio output device are needed.

The Windows builds first check static C++/pthread linkage with both toolchain
drivers using `tools/verify_windows_linkage.cpp`, including a thread and an
exception. 
The complete static library group is passed as one linker argument so FFmpeg
9's C++ driver selection cannot reorder the runtime libraries. Windows pkg-config
link flags explicitly select the static winpthread archive, preventing encoder
dependencies from mixing pthread DLL import libraries with the static runtime.
Compiler-supplied C++/GCC runtime entries from pkg-config are filtered out; the
explicit static C++ group and compiler driver provide those libraries instead.
An explicit `-lgcc_s` would otherwise bypass `-static-libgcc` and add a DLL import.
The linkage probe runs again with the encoder dependency flags before FFmpeg
compilation. Packaged DLLs must still pass the final dependency check.

Use `av3a` to verify an AV3A sample through MP4, TS and raw-stream remuxing
without decoding (for example, `"$ROOT/package/verify_runtime" /path/to/sample.mp4 av3a`).
MKV AV3A mapping is not included.

Use `audio` to select the best audio track, `dra` to explicitly select a DRA
track, or `cavsvideo` to force the raw CAVS demuxer. An optional fourth argument
sets the frame limit (1–10000); limits above 64 replay TS input from byte zero
after draining, which also supports short inputs containing a single keyframe.
Sample files are not bundled
with the repository or uploaded by the workflows.

## Third-Party Libraries

- FFmpeg: https://ffmpeg.org/
- x264: https://code.videolan.org/videolan/x264
- x265: https://github.com/Multicorewareinc/x265
- libvpx: https://chromium.googlesource.com/webm/libvpx
- libaom: https://aomedia.googlesource.com/aom
- SVT-AV1: https://gitlab.com/AOMediaCodec/SVT-AV1
- dav1d: https://code.videolan.org/videolan/dav1d
- LAME: https://lame.sourceforge.io/
- zlib: https://zlib.net/
- NVIDIA codec headers: https://github.com/FFmpeg/nv-codec-headers
- AMD AMF headers: https://github.com/GPUOpen-LibrariesAndSDKs/AMF
- Intel libvpl: https://github.com/intel/libvpl
- Opus: https://opus-codec.org/
- uavs3d: https://github.com/uavs3/uavs3d
- davs2-10bit: https://github.com/xatabhk/davs2-10bit
- AV3A demux/mux, AATF tables and headers: [OpenHarmony third_party_ffmpeg](https://github.com/openharmony/third_party_ffmpeg) (original container implementation: [ac883016](https://github.com/openharmony/third_party_ffmpeg/commit/ac883016d94bb95354e2824a501702f64c9ad945), Shuai Liu, 2024-11-01)
- ffmpeg_cavs_dra patch source: https://github.com/maliwen2015/ffmpeg_cavs_dra
- libass 0.17.4: https://github.com/libass/libass
- FreeType 2.13.3: https://github.com/freetype/freetype
- HarfBuzz 10.2.0: https://github.com/harfbuzz/harfbuzz
- FriBidi 1.0.16: https://github.com/fribidi/fribidi
- libunibreak 6.1: https://github.com/adah1972/libunibreak

## Workflows

- [`.github/workflows/build-ffmpeg-runtime-windows.yml`](./.github/workflows/build-ffmpeg-runtime-windows.yml)

## Disc image input

GPL builds statically embed libbluray 1.5.0, libudfread 1.2.0, libdvdread 7.1.1, libdvdnav 7.0.0 and libdvdcss 1.6.0 into `avformat`. Shared runtime packages require no separate disc DLLs, dylibs or SOs. LGPL builds include only libbluray and libudfread, and do not enable DVD input.

`tools/build_disc_runtime.sh` downloads pinned, SHA-256 checked sources and builds PIC static archives with Meson. `tools/embed_discs.sh` adds the archive objects and the required public exports to avformat. The GUI can resolve its libbluray/libdvdread calls from avformat, just as libass APIs are exposed by avfilter. DVD CSS support is linked directly through libdvdcss rather than relying on a system plugin. No libaacs or libbdplus is bundled; protected Blu-ray input remains unsupported. BD-J, menus, font rendering and XML metadata dependencies are disabled.

The six GPL CI jobs compile `verify_discs.h` through `verify_runtime.c` against the packaged libraries, checking all APIs used by the GUI, DVD input and VOB/PGS subtitle decoders. Existing platform dependency checks reject unexpected dynamic dependencies.

Static linking does not remove upstream licensing requirements. libbluray/libudfread use LGPL-2.1-or-later; libdvdread/libdvdnav/libdvdcss use GPL-2.0-or-later. Versions and build sources above form part of the runtime source distribution.
