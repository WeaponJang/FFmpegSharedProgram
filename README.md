# FFmpegSharedProgram

一个 GitHub Actions 工作流，用于为 Windows x64 构建 FFmpeg 共享库运行时和静态开发 SDK，包含软件编码、字幕解码与 libass 渲染，启用 `libuavs3d`，并在 GPL 构建中启用 `libdavs2`（来自 `davs2-10bit`）。

## 产物

- `windows-latest`：win64 `.dll` 和 `.exe`

每个运行时包含七个 FFmpeg 共享库。libass 以静态方式链接进 libavfilter，并由 libavfilter 导出其公开 API；不需要单独的 libass 运行时文件。

- `libuavs3d` 始终从源码构建为静态依赖，并链接进 FFmpeg。
- `libdavs2`（`davs2-10bit`）从源码构建，在 `license_flavor=gpl` 时静态链接。
- 运行时产物不包含单独的 `libuavs3d`/`libdavs2` 动态库。
- libass、FreeType、HarfBuzz、FriBidi 和 libunibreak 均静态链接进 libavfilter，这些依赖不会产生额外的运行时库。
- Windows 运行时通过 Windows 系统 API 启用 D3D11VA 和 DXVA2 硬件解码，不需要额外的运行时 DLL。win64 使用 MSYS2 MinGW64 GCC 构建。

构建过程会把第三方源码下载到工作流临时工作根目录（GitHub Actions 中为 `$RUNNER_TEMP/ffmpeg-runtime-build`），并对 `davs2-10bit` 和 FFmpeg 应用少量本地补丁：

- `patches/davs2-10bit/0001-enable-10bit-build-and-propagate-frame-packet-position.patch`
  - 启用 `davs2-10bit` 的 10-bit 构建，
  - 通过 `libdavs2` 输出传递解码侧的数据包文件位置元数据。
- `patches/davs2-10bit/0002-x86-build-avx-codepaths-as-dispatch-only.patch`
  - 让通用的 `x86_64` 目标文件保持在 SSE4.x 基线上，而不是用 `-mavx` 编译整个库，
  - 单独构建 AVX 和 AVX2 的编译单元，使运行时 CPUID 分派对较旧和较新的 x86 设备都保持兼容。
- [`patches/davs2-10bit/0004-export-sequence-display-color-description.patch`](./patches/davs2-10bit/0004-export-sequence-display-color-description.patch)
  - 读取 AVS2 序列显示范围和色彩描述，并随每个解码帧返回其所属的头信息。
- [`patches/davs2-10bit/0005-x86-10bit-motion-compensation.patch`](./patches/davs2-10bit/0005-x86-10bit-motion-compensation.patch)
  - 在 `x86_64` 上为 10-bit 运动补偿编译单元启用 GCC 树向量化，同时保持通用 SSE4.x 基线，并对其他所有目标文件维持全局 `-fno-tree-vectorize` 策略，
  - 为 10-bit AVS2 新增 AVX2 亮度和色度插值内核，并通过现有的运行时 CPUID 分派进行选择，
  - 为不支持 AVX2 的 CPU 保留原有的标量运动补偿回退路径。
- [`patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch`](./patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch)
  - 在 EOF 解码前从缓冲码流中移除 AVS2 伪起始码位，与正常数据包路径保持一致，防止码流在没有序列结束码的情况下终止时尾帧损坏。

参考图像遵循上游 DPB 生命周期规则。`i_ref_count` 为零只表示当前没有工作线程持有该图像；`b_refered_by_others` 仍可能为后续帧保留它。过早回收这类图像会破坏有效的长参考 GOP。
FFmpeg 的 AVS2 重置补丁会在显式缓冲区刷新时重新创建原生解码器，在 seek 之后清除 DPB/RPS 状态，同时保持 EOF 排空逻辑独立。

- [`patches/ffmpeg/0001-avs-dra-runtime.patch`](./patches/ffmpeg/0001-avs-dra-runtime.patch)
  - 引入现有的原生 AVS+/DRA 解码器，并将其集成移植到 FFmpeg 9，
  - 保留上游 9.x CAVS 解析器的序列头解析，
  - 修复异步解码和帧重排序过程中的 CAVS 数据包来源追踪，
  - 在排空时输出最后一个延迟的 CAVS 参考图像，并使用其自身的数据包时间戳，包括在刷新后从关键帧重新开始解码的情况，
  - 为 AVS+/AVS2/AVS3 导出可选的解码侧字节位置，而不恢复已移除的 `AVFrame.pkt_pos` ABI 成员。

- [`patches/ffmpeg/0002-av3a-demux-probing.patch`](./patches/ffmpeg/0002-av3a-demux-probing.patch)
  - 在裸流和 MPEG-TS 中识别 AV3A（Audio Vivid，菁彩声），包括在节目表到达之前，
  - 在没有 AV3A 解码器 SDK 的情况下读取音频参数，探测和解析器缓冲都有上限。

- [`patches/ffmpeg/0003-av3a-container-remux.patch`](./patches/ffmpeg/0003-av3a-container-remux.patch)
  - 增加 AV3A 的 MP4 配置读写、MPEG-TS 信令和裸流输出，
  - 在没有 AV3A 解码器或编码器 SDK 的情况下保留压缩数据包。

- [`patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch`](./patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch)
  - 将 AVS2 色彩标识映射为 FFmpeg 的范围、基色、传递特性和矩阵字段，包括 BT.2020、PQ 和 HLG，
  - 当码流未提供色彩信息时保留容器中的色彩信息；在 GPL 构建中与打过补丁的静态 davs2 一起应用。

- [`patches/ffmpeg/0005-embed-libass-in-avfilter.patch`](./patches/ffmpeg/0005-embed-libass-in-avfilter.patch)
  - 将静态 libass 目标文件并入 libavfilter，并在 win64 上精确保留公开 API 导出，
  - 使用 `tools/embed_libass.sh` 在配置 FFmpeg 之前准备好目标文件和上游 API 列表。

- [`patches/ffmpeg/0006-av3a-stream-metadata.patch`](./patches/ffmpeg/0006-av3a-stream-metadata.patch)
  - 以流元数据的形式暴露 Audio Vivid 的内容类型、声道床声道数/布局、对象数量和 HOA 阶数，
  - 保留编解码器的声道计数；一个带四个对象的 7.1.4 声道床仍有 16 个编码分量。

- [`patches/ffmpeg/0007-embed-disc-libraries-in-avformat.patch`](./patches/ffmpeg/0007-embed-disc-libraries-in-avformat.patch)
  - 将静态的 libbluray/libudfread 目标文件（GPL 构建中还包括 libdvdread/libdvdnav/libdvdcss）并入 avformat，并导出 GUI 使用的公开光盘 API。

- [`patches/ffmpeg/0008-libdavs2-reset-reference-state-on-seek.patch`](./patches/ffmpeg/0008-libdavs2-reset-reference-state-on-seek.patch)
  - 在显式刷新时重新创建原生 libdavs2 解码器，使 seek 之后清除 DPB/RPS 状态，同时保持 EOF 排空逻辑独立（在 GPL 构建中应用）。

关于源码来源、位置元数据、内存分配行为以及各解码器特定的 opaque 约定，请参阅 [`patches/ffmpeg/README.md`](./patches/ffmpeg/README.md)。

## 硬件解码与编码

`tools/build_hwaccel_runtime.sh` 准备固定版本的头文件和静态库，并为 win64 目标生成 FFmpeg 配置选项：

| 运行时 | 解码 | 编码 |
| --- | --- | --- |
| Windows x64 | D3D11VA、DXVA2、NVDEC | NVENC、AMF、QSV、Media Foundation |

每种编码 API 都覆盖 H.264、HEVC 和 AV1。编解码器能否真正工作取决于 GPU 及其驱动，因此应用程序在提供某个编码器之前应先用一段短视频试编码。请设置超时，因为有问题的驱动可能导致程序停止响应。

- 驱动和系统媒体库均在运行时加载。软件包不包含它们，在没有这些组件的系统上仍能正常启动。
- NVIDIA 编解码器头文件 12.1.14.1 要求 Windows 上的 NVIDIA 驱动版本不低于 531.61。
  更新的头文件会抬高这一要求。
- 不注册那些只能通过名称选择的厂商专用解码器；
  解码统一使用 FFmpeg 自带解码器的硬件加速。

`tools/verify_hardware.c` 无需样本文件即可测试当前机器的 GPU。它会将硬件解码的图像与软件解码结果进行比较，并对每个硬件编码器的输出进行解码以与源视频比较。

## 软件编码支持

运行时还提供软件编码器，用于将来实现帧精确的边界重编码以及常规格式转换。把编码器构建进运行时，并不意味着 GUI 会增加这些导出模式，也不保证新编码的 GOP 能拼接到任何源码流中。

| 用途 | 编码器 |
| --- | --- |
| H.264（GPL） | x264，支持 8/10-bit YUV 和隔行扫描；通过 libx264rgb 支持 RGB 输入 |
| HEVC（GPL） | x265 multilib，8/10/12-bit API 合并在一个静态库中 |
| 网络视频 | 通过 libvpx 支持 VP8/VP9，包括高位深 VP9；通过 SVT-AV1 和 libaom 支持 AV1 |
| MPEG 视频 | 原生 MPEG-1、MPEG-2 和 MPEG-4 Part 2 |
| 无损及中间格式视频 | FFV1、HuffYUV/FFVHuff、Ut Video、ProRes、DNxHD/DNxHR 和 raw video |
| AVI 文件常用视频 | MS-MPEG4 v2/v3、WMV1/WMV2、Cinepak、DV、MagicYUV、CineForm 和 ZMBV |
| 压缩音频 | AAC、AC-3/E-AC-3、MP2、通过 LAME 的 MP3、Opus、WMA v1/v2 以及 MS/IMA ADPCM |
| 无损音频 | FLAC、ALAC、WavPack、TTA 以及常见的整型/浮点 PCM 格式（两种字节序） |
| 图像与字幕 | MJPEG、BMP、TIFF、GIF、ASS、mov_text、SRT、WebVTT、DVB 和 DVD 字幕 |

`tools/build_encoder_runtime.sh` 构建固定版本、经 SHA-256 校验的静态源码：

- x264：`b35605ace3ddf7c1a5d67a2eb553f034aef41d55`（仅 GPL 构建）。
- x265：4.3（仅 GPL 构建）。
- libvpx：1.17.0；libaom：3.15.3；SVT-AV1：4.3.0。
- Opus：1.6.1；LAME：4.1。
- dav1d：1.5.5，首选的 AV1 软件解码器。
- zlib：1.3.2，用于 TSCC、ZMBV、PNG 等基于 zlib 的编解码器，以及 Matroska 和 MOV 的压缩数据。
  其符号带有 `z_` 前缀，这样静态链接的使用方也可以再链接另一份 zlib。

构建脚本使用同一份生成的 FFmpeg 编码器选项，并在编译前检查每个请求的编码器都已被启用。
这些依赖被链接进 avcodec，不会产生额外打包的 DLL。运行时清单包含编码器列表和源码版本。现有的依赖检查仍会拒绝意外的动态库。x265 归档合并了分别构建的 8/10/12-bit 目标文件；只提供 8-bit 归档会在不知不觉中丢失高位深编码能力。

工作流构建的是 GPL 配置。构建脚本也接受 `lgpl` 许可类型（不包含 x264/x265），但工作流不会运行它。没有引入任何 nonfree 的编码器 SDK。

FFmpeg 提供 VC-1/WMV3 解码器，但没有 VC-1 编码器。

不包含 AVS/AVS2/AVS3 以及 Audio Vivid/DRA 的编码。上游 xavs2 项目仍将高位深和 ARM 优化列为未完成的工作；uavs3e 需要单独的 FFmpeg 编码器集成和跨平台验证。能解码并不意味着有对应的编码器。
边界重编码过程中的 Dolby Vision 保留和 HDR 元数据处理，也需要在应用程序侧实现和验证。

## 工作流输入

工作流固定为：

- `ffmpeg_version`：`9.0.2`
- `license_flavor`：`gpl`

手动运行使用 `workflow_dispatch`，没有自定义输入字段。

构建脚本只接受 FFmpeg `9.0.x`。为限制编译器内存峰值，构建并发默认最多四个任务；可通过设置 `BUILD_JOBS` 覆盖。

## FFmpeg 9 ABI

| 库 | ABI 主版本 |
| --- | ---: |
| avutil | 61 |
| avcodec | 63 |
| avformat | 63 |
| avdevice | 63 |
| avfilter | 12 |
| swscale | 10 |
| swresample | 7 |

`libpostproc` 已在上游移除，不再打包。这些库要求使用 FFmpeg 9 的绑定；使用 FFmpeg 7 绑定的应用程序必须先迁移，才能采用此运行时。

## 字幕预览支持

FFmpeg 提供文本字幕解码（包括 MP4 mov_text、SRT、SSA/ASS 和 WebVTT）和位图字幕解码（PGS、DVB 和 DVD），以及 CEA-608 字幕。
已启用 `ass`、`mov_text`、`subrip`（SRT）和 `webvtt` 字幕编码器，用于封装时的文本字幕转换。已启用 `ass` 和 `subtitles` 滤镜。

应用程序可以调用 libavfilter 导出的 `ass_*` API，将 SSA/ASS 渲染为透明位图叠加层，包括样式、动画和复杂的文本排版。解码后的文本字幕也可以交给 libass 走同一条预览路径。PGS/DVB/DVD 字幕本身已解码为位图，应由应用程序自行合成。
容器支持取决于每条轨道所承载的字幕编解码器。

`tools/build_subtitle_runtime.sh` 构建固定版本、经 SHA-256 校验的静态源码。
[libass Meson 补丁](./patches/libass/0001-meson-static-assembly.patch) 将单独编译的汇编目标文件包含进安装的归档中。
`tools/embed_libass.sh` 把所有 libass 目标文件加入 libavfilter，并将其字幕导出限制为上游 `libass.sym` 公开 API 列表。
字体和排版实现的符号保持内部使用。运行时清单记录了各版本。

## 静态开发包

工作流以三个独立 GitHub Actions artifact 的形式上传三个目录（每个下载后为单层 ZIP）：

- `ffmpeg-runtime-win64-gpl-shared-9.0.2`：`ffmpeg.exe`、`ffprobe.exe` 和七个 FFmpeg DLL。
- `ffmpeg-runtime-win64-gpl-static-9.0.2`：自包含的 `ffmpeg.exe` 和 `ffprobe.exe`，不带 FFmpeg DLL。
- `ffmpeg-runtime-win64-gpl-static-sdk-9.0.2`：七个 FFmpeg 归档、其第三方静态依赖、公开的 FFmpeg/libass/光盘头文件、构建清单，以及可重定位的 `ffmpeg-static` pkg-config 模块。

在 MSYS2 MinGW64 shell 中，按以下方式将使用方程序链接到 SDK：

```sh
export PKG_CONFIG_LIBDIR=lib/pkgconfig
export PKG_CONFIG_PATH=
gcc player.c $(pkgconf --static --cflags --libs ffmpeg-static) -o player.exe
```

静态包仍使用 Windows 系统库。

## 运行时加载与诊断

请从同一个运行时包、同一目录加载全部七个库。字幕渲染使用 libavfilter 中内嵌的 libass API；不要另外加载单独的 libass 共享库。

在使用原生结构体之前，应用程序必须对照上表检查 FFmpeg ABI 主版本。在渲染文本字幕之前，请在 API 主版本 0 内检查 `ass_library_version() >= 0x01704000`，并确认应用程序用到的每一个 `ass_*` 入口点都能从 libavfilter 中解析出来。FFmpeg 文件名或 ABI 主版本匹配，并不保证字幕支持可用。

报告缺失文件、不兼容版本、缺失入口点和加载器错误时，请附带失败的库路径。当这些检查失败时，请恢复完整匹配的运行时包。如果 libavfilter 能成功加载但缺少字幕 API，应用程序可以保留普通预览功能，并在用户请求文本字幕渲染时报告缺少该支持。

## 验证

工作流在上传之前会对每个软件包运行冒烟测试。共享包和静态包必须包含 `ffmpeg.exe`、`ffprobe.exe` 和 `manifest.txt`，并且两个程序都必须能以 `-version` 启动，这证明 Windows 加载器能解析全部依赖。静态 SDK 必须包含 `ffmpeg-static.pc`、FFmpeg 归档和头文件；pkg-config 模块必须能被 `pkgconf --static` 解析，且不得包含构建机上的绝对路径。

Windows 构建首先使用 `tools/verify_windows_linkage.cpp` 对两种工具链驱动检查静态 C++/pthread 链接，包含一个线程和一个异常。
完整的静态库组作为一个链接参数传入，这样 FFmpeg 9 选择 C++ 驱动时无法重排运行时库。Windows pkg-config 链接参数显式选择静态 winpthread 归档，防止编码器依赖把 pthread DLL 导入库混入静态运行时。
pkg-config 中由编译器提供的 C++/GCC 运行时条目会被过滤掉；改由显式的静态 C++ 库组和编译器驱动提供这些库。
否则显式的 `-lgcc_s` 会绕过 `-static-libgcc` 并引入一个 DLL 导入。
链接探针会在 FFmpeg 编译之前，携带编码器依赖参数再运行一次。打包后的 DLL 和 EXE 仍必须通过最终的依赖检查，该检查会拒绝包目录和 Windows 系统 DLL 列表之外的任何导入。

`tools/verify_hardware.c` 在构建之后作为仅用于诊断的步骤运行。它报告当前 runner GPU 能解码和编码的内容；该步骤不会导致工作流失败，其任何内容也不会被上传。

## 第三方库

- FFmpeg：https://ffmpeg.org/
- x264：https://code.videolan.org/videolan/x264
- x265：https://github.com/Multicorewareinc/x265
- libvpx：https://chromium.googlesource.com/webm/libvpx
- libaom：https://aomedia.googlesource.com/aom
- SVT-AV1：https://gitlab.com/AOMediaCodec/SVT-AV1
- dav1d：https://code.videolan.org/videolan/dav1d
- LAME：https://lame.sourceforge.io/
- zlib：https://zlib.net/
- NVIDIA 编解码器头文件：https://github.com/FFmpeg/nv-codec-headers
- AMD AMF 头文件：https://github.com/GPUOpen-LibrariesAndSDKs/AMF
- Intel libvpl：https://github.com/intel/libvpl
- Opus：https://opus-codec.org/
- uavs3d：https://github.com/uavs3/uavs3d
- davs2-10bit：https://github.com/xatabhk/davs2-10bit
- AV3A 解封装/封装、AATF 表和头文件：[OpenHarmony third_party_ffmpeg](https://github.com/openharmony/third_party_ffmpeg)（原始容器实现：[ac883016](https://github.com/openharmony/third_party_ffmpeg/commit/ac883016d94bb95354e2824a501702f64c9ad945)，Shuai Liu，2024-11-01）
- ffmpeg_cavs_dra 补丁来源：https://github.com/maliwen2015/ffmpeg_cavs_dra
- libass 0.17.4：https://github.com/libass/libass
- FreeType 2.13.3：https://github.com/freetype/freetype
- HarfBuzz 10.2.0：https://github.com/harfbuzz/harfbuzz
- FriBidi 1.0.16：https://github.com/fribidi/fribidi
- libunibreak 6.1：https://github.com/adah1972/libunibreak

## 工作流

- [`.github/workflows/build-ffmpeg-runtime-windows.yml`](./.github/workflows/build-ffmpeg-runtime-windows.yml)

## 光盘镜像输入

GPL 构建将 libbluray 1.5.0、libudfread 1.2.0、libdvdread 7.1.1、libdvdnav 7.0.0 和 libdvdcss 1.6.0 静态嵌入 `avformat`。共享运行时包不需要单独的光盘 DLL。`lgpl` 类型只包含 libbluray 和 libudfread，且不启用 DVD 输入。

`tools/build_disc_runtime.sh` 下载固定版本、经 SHA-256 校验的源码，并用 Meson 构建 PIC 静态归档。`tools/embed_discs.sh` 将归档目标文件和所需的公开导出加入 avformat。GUI 可以从 avformat 解析其 libbluray/libdvdread 调用，就像 libass API 由 avfilter 导出一样。DVD CSS 支持直接通过 libdvdcss 链接，而不依赖系统插件。不捆绑 libaacs 或 libbdplus；受保护的蓝光输入仍不受支持。BD-J、菜单、字体渲染和 XML 元数据依赖均已禁用。

打包后的 DLL 和 EXE 会被检查为只导入包目录或 Windows 系统 DLL 中的文件，因此内嵌的光盘库不会带来任何运行时依赖。

静态链接并不能免除上游的许可要求。libbluray/libudfread 使用 LGPL-2.1-or-later；libdvdread/libdvdnav/libdvdcss 使用 GPL-2.0-or-later。上述版本和构建来源构成运行时源码分发的一部分。
