#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

# 软件编码器由公共依赖脚本构建，并通过显式白名单启用。
# win64 使用 MSYS2 UCRT64 GCC 构建（见下方 TOOLCHAIN_* 说明）。
#
# 工具链口径（与 workflow build-ffmpeg-runtime-windows.yml 保持一致）：
# - MSYS2 环境：UCRT64，编译器为 mingw-w64-ucrt-x86_64-gcc
#   （绝对路径 /ucrt64/bin/gcc；无前缀 gcc/g++ 在 UCRT64 shell 里即指向它）
# - 目标三元组仍是 x86_64-w64-mingw32，产物是原生 win64 PE，FFmpeg 内部的
#   pkg-config arch 目录仍叫 "win64"（FF_PKG_CONFIG_ARCH），这与 MSYS2 的
#   UCRT64/MSYS 子系统名是两回事，不要混淆
# - 运行时基线：UCRT64 产物依赖 UCRT（ucrtbase.dll、VCRUNTIME*.dll、
#   api-ms-win-*.dll），这些是 Windows 10+ 系统组件，不属于“外部依赖”，
#   因此不在 RUNTIME_DLL_DENYLIST 内；产物最低支持 Windows 10，而非 Win7

FFMPEG_VERSION="${1:?usage: build_ffmpeg_runtime_windows.sh <ffmpeg-version> <gpl|lgpl> [work-root] }"
LICENSE_FLAVOR="${2:?usage: build_ffmpeg_runtime_windows.sh <ffmpeg-version> <gpl|lgpl> [work-root] }"
WORK_ROOT="${3:-$PWD/.ffmpeg-runtime-build-win64}"
mkdir -p "$WORK_ROOT"
WORK_ROOT="$(cd "$WORK_ROOT" && pwd)"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

case "$LICENSE_FLAVOR" in
  gpl|lgpl)
    ;;
  *)
    echo "Unsupported license flavor: $LICENSE_FLAVOR" >&2
    exit 1
    ;;
esac

ARCHIVE_NAME="ffmpeg-$FFMPEG_VERSION.tar.xz"
SOURCE_URL="https://ffmpeg.org/releases/$ARCHIVE_NAME"
UAVS3D_GIT_URL="https://github.com/uavs3/uavs3d.git"
UAVS3D_GIT_REF="0e20d2c291853f196c68922a264bcd8471d75b68"
DAVS2_GIT_URL="https://github.com/xatabhk/davs2-10bit.git"
DAVS2_GIT_REF="21d64c8f8e36af71fc7a488cd6f789c86cdd1200"
STATIC_INSTALL_ROOT="$WORK_ROOT/static-install"
SOURCE_ROOT="$WORK_ROOT/src"
SOURCE_ARCHIVE="$SOURCE_ROOT/$ARCHIVE_NAME"
SOURCE_DIR="$SOURCE_ROOT/ffmpeg-$FFMPEG_VERSION"
UAVS3D_SOURCE_DIR="$SOURCE_ROOT/uavs3d"
UAVS3D_BUILD_DIR="$UAVS3D_SOURCE_DIR/build/cmake"
UAVS3D_INSTALL_ROOT="$WORK_ROOT/uavs3d-install"
DAVS2_SOURCE_DIR="$SOURCE_ROOT/davs2"
DAVS2_BUILD_DIR="$DAVS2_SOURCE_DIR/build"
DAVS2_INSTALL_ROOT="$WORK_ROOT/davs2-install"
DAVS2_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0001-enable-10bit-build-and-propagate-frame-packet-position.patch"
DAVS2_COMPAT_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0002-x86-build-avx-codepaths-as-dispatch-only.patch"
DAVS2_COLOR_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0004-export-sequence-display-color-description.patch"
DAVS2_EOF_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0006-preprocess-buffered-bitstream-on-eof.patch"
DAVS2_MC_PATCH_PATH="$REPO_ROOT/patches/davs2-10bit/0005-x86-10bit-motion-compensation.patch"
FFMPEG_RUNTIME_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0001-avs-dra-runtime.patch"
FFMPEG_AV3A_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0002-av3a-demux-probing.patch"
FFMPEG_AV3A_CONTAINER_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0003-av3a-container-remux.patch"
FFMPEG_AV3A_METADATA_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0006-av3a-stream-metadata.patch"
FFMPEG_DAVS2_COLOR_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0004-libdavs2-export-sequence-display-color-metadata.patch"
FFMPEG_DAVS2_RESET_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0008-libdavs2-reset-reference-state-on-seek.patch"
FFMPEG_LIBASS_EMBED_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0005-embed-libass-in-avfilter.patch"
SUBTITLE_INSTALL_ROOT="$WORK_ROOT/subtitle-install"
ENCODER_INSTALL_ROOT="$WORK_ROOT/encoder-install"
HWACCEL_INSTALL_ROOT="$WORK_ROOT/hwaccel-install"
DISC_INSTALL_ROOT="$WORK_ROOT/disc-install"
FFMPEG_DISC_EMBED_PATCH_PATH="$REPO_ROOT/patches/ffmpeg/0007-embed-disc-libraries-in-avformat.patch"
INSTALL_ROOT="$WORK_ROOT/install"
PACKAGE_ROOT="$WORK_ROOT/package"
RUNTIME_ROOT="$PACKAGE_ROOT"
STATIC_PACKAGE_ROOT="$WORK_ROOT/static-package"
PKG_CONFIG_BIN="${PKG_CONFIG_BIN:-pkgconf}"
CPU_COUNT="${BUILD_JOBS:-$(nproc)}"
ENABLE_LIBDAVS2=false

case "$FFMPEG_VERSION" in
  9.0.*) ;;
  *) echo "This patch set targets FFmpeg 9.0.x: $FFMPEG_VERSION" >&2; exit 1 ;;
esac
if [[ ! "$CPU_COUNT" =~ ^[1-9][0-9]*$ ]]; then
  echo "BUILD_JOBS must be a positive integer" >&2
  exit 1
fi
# Keep peak compiler memory bounded; an explicit BUILD_JOBS overrides the cap.
if [[ -z "${BUILD_JOBS:-}" && "$CPU_COUNT" -gt 4 ]]; then
  CPU_COUNT=4
fi

# FFmpeg 共享库文件名带 soname 主版本号（如 avutil-61.dll），会随版本变化。
# 因此这里不硬编码文件名：shared 构建安装后从 $INSTALL_ROOT/bin 动态收集，
# 并按“去掉版本号后的库名集合”校验（见下方 shared 分支）。

PROGRAM_NAMES=(
  ffmpeg.exe
  ffprobe.exe
)

WIN_CC=gcc
WIN_CXX=g++
STATIC_CXX_LIBS="-Wl,-Bstatic,-lstdc++,-lwinpthread,-Bdynamic"
STATIC_RUNTIME_FLAGS=(-static-libgcc -static-libstdc++)
FF_PKG_CONFIG_ARCH=win64

# FFmpeg 会把单独的 -lstdc++/-lc++ 移交给 C++ 驱动；将静态库组保持为一个链接参数，
# 保证切换驱动后仍按 C++ 运行时、线程库的顺序解析引用。
# llvm-objdump 的 COFF 导入表输出与 GNU objdump 不完全一致，先按 GNU 格式解析，
# 再回退到 llvm-readobj；两者都解析不出但确实存在导入表时按失败处理。
dll_dependencies() {
  local binary="$1" names imports_raw readobj
  names="$(objdump -p "$binary" | awk '/DLL Name:/{print $3}' | sort -u)"
  if [[ -z "$names" ]]; then
    # -print-prog-name 只打印解析出的路径；先取路径再单独调用。
    readobj="$("$WIN_CC" -print-prog-name=llvm-readobj)"
    imports_raw="$("$readobj" --coff-imports "$binary")"
    names="$(printf '%s\n' "$imports_raw" | awk '/^ +Name: /{print $2}' | sort -u)"
    if [[ -z "$names" && "$(printf '%s\n' "$imports_raw" | grep -c '^Import {')" -gt 0 ]]; then
      echo "Could not parse the import table of $binary" >&2
      printf '%s\n' "$imports_raw" >&2
      exit 1
    fi
  fi
  printf '%s\n' "$names"
}

RUNTIME_DLL_DENYLIST=(
  LIBGCC_S_*.DLL LIBWINPTHREAD-*.DLL LIBSTDC++-*.DLL
  LIBGFORTRAN-*.DLL LIBGOMP-*.DLL LIBFFI-*.DLL LIBSSP-*.DLL
  MSYS-2.0.DLL CYGWIN1.DLL
)


is_system_dll() {
  # 语义改为“是否允许直接依赖”：黑名单命中则拒绝，其余放行。
  # UCRT64 下 ucrtbase / VCRUNTIME / api-ms-win-* 等 UCRT 组件属 Windows 10+
  # 系统运行库，未进黑名单即放行；产物最低支持 Windows 10（非 Win7）。
  local dependency_upper="$1" pattern
  for pattern in "${RUNTIME_DLL_DENYLIST[@]}"; do
    [[ "$dependency_upper" == $pattern ]] && return 1
  done
  return 0
}

mkdir -p "$SOURCE_ROOT" "$INSTALL_ROOT" "$RUNTIME_ROOT"

# pkgconf 对齐自检（UCRT64）：确认 PKG_CONFIG_BIN 解析到的是 UCRT64 工具链
# 自带的 pkgconf，而不是 msys(/usr) 或 MINGW64(/mingw64) 的同名工具，避免
# .pc 搜索前缀串到别的子系统导致依赖探测静默失败或装错库。
pkgconf_selfcheck() {
  local bin_path real_path
  bin_path="$(command -v "$PKG_CONFIG_BIN" || true)"
  if [[ -z "$bin_path" ]]; then
    echo "pkgconf not found on PATH (PKG_CONFIG_BIN=$PKG_CONFIG_BIN). Install mingw-w64-ucrt-x86_64-pkgconf." >&2
    exit 1
  fi
  real_path="$(cd "$(dirname "$bin_path")" && pwd)/$(basename "$bin_path")"
  case "$real_path" in
    /ucrt64/*|/c/msys64/ucrt64/*|*:/ucrt64/*|*ucrt64*)
      ;;
    *)
      echo "Warning: PKG_CONFIG_BIN resolves to $real_path, expected a /ucrt64/ path." >&2
      echo "         UCRT64 builds should use the ucrt64 pkgconf to avoid cross-prefix .pc leaks." >&2
      ;;
  esac
  # 记录实际 pkg-config 搜索前缀，便于排查依赖探测问题。
  echo "pkgconf: $real_path"
  echo "pkg-config default path: $("$PKG_CONFIG_BIN" --variable pc_path pkg-config 2>/dev/null || echo unknown)"
}
pkgconf_selfcheck

# 同时检查直接 pthread 调用与 C++ 线程引用，禁止混入动态线程或 C++ 运行库。
verify_static_linkage() {
  local driver dependency dependency_upper
  "$WIN_CXX" -O2 -c "$SCRIPT_DIR/verify_windows_linkage.cpp" -o "$WORK_ROOT/linkage-probe.o"
  for driver in "$WIN_CC" "$WIN_CXX"; do
    "$driver" "${STATIC_RUNTIME_FLAGS[@]}" "$WORK_ROOT/linkage-probe.o" \
      "$@" "$STATIC_CXX_LIBS" -o "$WORK_ROOT/linkage-probe.exe"
    objdump -p "$WORK_ROOT/linkage-probe.exe" > "$WORK_ROOT/linkage-probe.imports.txt"
    while IFS= read -r dependency; do
      dependency_upper="$(printf '%s' "$dependency" | tr '[:lower:]' '[:upper:]')"
      if ! is_system_dll "$dependency_upper"; then
        echo "Forbidden runtime dependency: $dependency" >&2
        printf 'Encoder dependency flags:' >&2
        printf ' %q' "$@" >&2
        printf '\nImported DLLs:\n' >&2
        dll_dependencies "$WORK_ROOT/linkage-probe.exe" >&2
        exit 1
      fi
    done < <(dll_dependencies "$WORK_ROOT/linkage-probe.exe")
    "$WORK_ROOT/linkage-probe.exe"
  done
  rm -f "$WORK_ROOT/linkage-probe.o" "$WORK_ROOT/linkage-probe.exe" "$WORK_ROOT/linkage-probe.imports.txt"
}
verify_static_linkage

# 校验一个已暂存的发布目录：其中每个 DLL / EXE 只能依赖同目录内的文件或 Windows 系统 DLL。
verify_runtime_dependencies() {
  local package_dir="$1"
  local label="$2"
  local binary dependency dependency_upper dependency_local

  for binary in "$package_dir"/*.dll "$package_dir"/*.exe; do
    if [[ ! -e "$binary" ]]; then
      continue
    fi
    while IFS= read -r dependency; do
      [[ -n "$dependency" ]] || continue

      dependency_upper="$(printf '%s' "$dependency" | tr '[:lower:]' '[:upper:]')"
      dependency_local="$package_dir/$dependency"

      if [[ -f "$dependency_local" ]]; then
        continue
      fi

      if ! is_system_dll "$dependency_upper"; then
        dll_dependencies "$binary" >&2
        echo "Unexpected external dependency in $label ($(basename "$binary")): $dependency" >&2
        exit 1
      fi
    done < <(dll_dependencies "$binary")
  done
}

# 把构建信息写入发布目录内的 manifest.txt；configure flags 按分支分别记录。
write_manifest() {
  local manifest_path="$1"
  local linkage="$2"
  shift 2
  local package_dir binary
  package_dir="$(dirname "$manifest_path")"

  {
    echo "FFmpeg version: $FFMPEG_VERSION"
    echo "License flavor: $LICENSE_FLAVOR"
    echo "Target architecture: win64"
    echo "Toolchain: MSYS2 UCRT64 (mingw-w64-ucrt-x86_64-gcc)"
    echo "Runtime baseline: Windows 10+ (links UCRT: ucrtbase/VCRUNTIME/api-ms-win-*)"
    echo "Package linkage: $linkage"
    echo "Blu-ray dependencies (static): libbluray 1.5.0, libudfread 1.2.0"
    if [[ "$LICENSE_FLAVOR" == gpl ]]; then
      echo "DVD dependencies (static): libdvdread 7.1.1, libdvdnav 7.0.0, libdvdcss 1.6.0"
    fi
    echo "Hardware decoding: D3D11VA, DXVA2${HARDWARE_CONFIG:+ (additional components: $HARDWARE_CONFIG)}"
    echo "Enable libuavs3d: true"
    echo "libuavs3d linkage: static"
    echo "libuavs3d revision: $UAVS3D_GIT_REF"
    echo "Enable libdavs2: $ENABLE_LIBDAVS2"
    if [[ "$ENABLE_LIBDAVS2" == true ]]; then
      echo "libdavs2 linkage: static"
      echo "libdavs2 revision: $DAVS2_GIT_REF"
      echo "libdavs2 bit depth: 10"
    fi
    cat "$SUBTITLE_INSTALL_ROOT/versions.txt"
    cat "$ENCODER_INSTALL_ROOT/versions.txt" "$HWACCEL_INSTALL_ROOT/versions.txt"
    echo "Built on: $(date -u +"%Y-%m-%dT%H:%M:%SZ")"
    echo
    echo "Configure flags:"
    printf '  %s\n' "$@"
    echo
    echo "Bundled binaries:"
    find "$package_dir" -maxdepth 1 -type f \( -name '*.dll' -o -name '*.exe' \) -print | sort
    echo
    echo "Dependency report:"
    for binary in "$package_dir"/*.dll "$package_dir"/*.exe; do
      if [[ ! -e "$binary" ]]; then
        continue
      fi
      echo "## $(basename "$binary")"
      dll_dependencies "$binary"
      echo
    done
  } >"$manifest_path"
}

if [[ ! -f "$SOURCE_ARCHIVE" ]]; then
  curl -fL --retry 3 "$SOURCE_URL" -o "$SOURCE_ARCHIVE"
fi

rm -rf "$SOURCE_DIR"
tar -xf "$SOURCE_ARCHIVE" -C "$SOURCE_ROOT"
# Release tarball 自带大写 VERSION 文件（仅记录版本号）；Windows 文件系统大小写
# 不敏感，FFmpeg 9 的 WinRT 采集 filter 经 wrl/client.h → libc++ <cstddef> 引入
# <version> 时会命中它并解析失败。构建只读取 RELEASE，VERSION 可安全删除。
rm -f "$SOURCE_DIR/VERSION" "$SOURCE_DIR/version"

# Apply exactly to this extracted tree, even when WORK_ROOT is inside this repository.
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_RUNTIME_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_RUNTIME_PATCH_PATH"
# AV3A 只增加探测和帧头解析，不依赖音频解码 SDK。
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_PATCH_PATH"
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_CONTAINER_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_CONTAINER_PATCH_PATH"
# AVS2 色彩补丁作用于使用扩展 davs2 头的 GPL 构建。
if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DAVS2_COLOR_PATCH_PATH" >/dev/null
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DAVS2_COLOR_PATCH_PATH"
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DAVS2_RESET_PATCH_PATH" >/dev/null
  patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DAVS2_RESET_PATCH_PATH"
fi
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_LIBASS_EMBED_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_LIBASS_EMBED_PATCH_PATH"
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_DISC_EMBED_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_DISC_EMBED_PATCH_PATH"
# 声道床和对象分别写入轨道元数据，保留原生总通道数。
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 --dry-run <"$FFMPEG_AV3A_METADATA_PATCH_PATH" >/dev/null
patch -d "$SOURCE_DIR" -p1 --batch --forward --fuzz=0 <"$FFMPEG_AV3A_METADATA_PATCH_PATH"

rm -rf "$INSTALL_ROOT" "$STATIC_INSTALL_ROOT" "$PACKAGE_ROOT" "$STATIC_PACKAGE_ROOT" "$UAVS3D_INSTALL_ROOT" "$UAVS3D_SOURCE_DIR" "$DAVS2_INSTALL_ROOT" "$DAVS2_SOURCE_DIR"
mkdir -p "$INSTALL_ROOT" "$RUNTIME_ROOT" "$UAVS3D_INSTALL_ROOT"

git init "$UAVS3D_SOURCE_DIR" >/dev/null
git -C "$UAVS3D_SOURCE_DIR" remote add origin "$UAVS3D_GIT_URL"
git -C "$UAVS3D_SOURCE_DIR" fetch --depth 1 origin "$UAVS3D_GIT_REF"
git -C "$UAVS3D_SOURCE_DIR" checkout --detach FETCH_HEAD

cmake -S "$UAVS3D_SOURCE_DIR" \
  -B "$UAVS3D_BUILD_DIR" \
  -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
  -DCMAKE_INSTALL_PREFIX="$UAVS3D_INSTALL_ROOT" \
  -DBUILD_SHARED_LIBS=OFF \
  -DCOMPILE_10BIT=1
cmake --build "$UAVS3D_BUILD_DIR" -j"$CPU_COUNT"
cmake --install "$UAVS3D_BUILD_DIR"

if [[ ! -f "$UAVS3D_INSTALL_ROOT/lib/libuavs3d.a" ]]; then
  echo "Static libuavs3d archive was not produced" >&2
  exit 1
fi

if find "$UAVS3D_INSTALL_ROOT" -type f \( -name 'libuavs3d*.dll' -o -name 'uavs3d*.dll' \) | grep -q .; then
  echo "Dynamic libuavs3d artifacts were produced unexpectedly" >&2
  exit 1
fi

if [[ ! -f "$UAVS3D_INSTALL_ROOT/lib/pkgconfig/uavs3d.pc" ]]; then
  mkdir -p "$UAVS3D_INSTALL_ROOT/lib/pkgconfig"
  cat >"$UAVS3D_INSTALL_ROOT/lib/pkgconfig/uavs3d.pc" <<EOF
prefix=$UAVS3D_INSTALL_ROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: uavs3d
Description: AVS3 decoder library
Version: 1.1.41
Libs: -L\${libdir} -luavs3d
Cflags: -I\${includedir}
EOF
fi

if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  ENABLE_LIBDAVS2=true

  git init "$DAVS2_SOURCE_DIR" >/dev/null
  git -C "$DAVS2_SOURCE_DIR" remote add origin "$DAVS2_GIT_URL"
  git -C "$DAVS2_SOURCE_DIR" fetch --depth 1 origin "$DAVS2_GIT_REF"
  git -C "$DAVS2_SOURCE_DIR" config core.autocrlf false
  git -C "$DAVS2_SOURCE_DIR" checkout --detach FETCH_HEAD

  DAVS2_PATCHES=("$DAVS2_PATCH_PATH" "$DAVS2_COMPAT_PATCH_PATH" "$DAVS2_COLOR_PATCH_PATH" "$DAVS2_MC_PATCH_PATH")
  DAVS2_PATCHES+=("$DAVS2_EOF_PATCH_PATH")
  for davs2_patch_path in "${DAVS2_PATCHES[@]}"; do
    if [[ ! -f "$davs2_patch_path" ]]; then
      echo "Missing davs2 patch file: $davs2_patch_path" >&2
      exit 1
    fi

    if ! git -C "$DAVS2_SOURCE_DIR" apply --check "$davs2_patch_path" 2>/dev/null; then
      if ! git -C "$DAVS2_SOURCE_DIR" apply --check --recount --ignore-space-change --ignore-whitespace "$davs2_patch_path" 2>/dev/null; then
        patch -d "$DAVS2_SOURCE_DIR" -p1 --dry-run -l <"$davs2_patch_path" >/dev/null
      fi
    fi

    if ! git -C "$DAVS2_SOURCE_DIR" apply "$davs2_patch_path" 2>/dev/null; then
      if ! git -C "$DAVS2_SOURCE_DIR" apply --recount --ignore-space-change --ignore-whitespace "$davs2_patch_path" 2>/dev/null; then
        patch -d "$DAVS2_SOURCE_DIR" -p1 --forward -l <"$davs2_patch_path"
      fi
    fi
  done

  DAVS2_CONFIGURE_DIR=""
  while IFS= read -r configure_path; do
    DAVS2_CONFIGURE_DIR="$(dirname "$configure_path")"
    break
  done < <(find "$DAVS2_BUILD_DIR" -maxdepth 2 -type f -name configure | sort)

  if [[ -z "$DAVS2_CONFIGURE_DIR" ]]; then
    echo "Could not locate davs2 configure script under $DAVS2_BUILD_DIR" >&2
    exit 1
  fi

  DAVS2_CONFIGURE_FLAGS=(--prefix="$DAVS2_INSTALL_ROOT" --disable-cli --enable-pic --bit-depth=10)
  pushd "$DAVS2_CONFIGURE_DIR" >/dev/null
  ./configure "${DAVS2_CONFIGURE_FLAGS[@]}"
  make -j"$CPU_COUNT"
  make install-lib-static
  popd >/dev/null

  DAVS2_PKG_CONFIG_FILE="$DAVS2_INSTALL_ROOT/lib/pkgconfig/davs2.pc"
  mkdir -p "$(dirname "$DAVS2_PKG_CONFIG_FILE")"
  cat >"$DAVS2_PKG_CONFIG_FILE" <<EOF
prefix=$DAVS2_INSTALL_ROOT
exec_prefix=\${prefix}
libdir=\${exec_prefix}/lib
includedir=\${prefix}/include

Name: davs2
Description: AVS2 (IEEE 1857.4) decoder library
Version: 1.6.0
Libs: -L\${libdir} -ldavs2 $STATIC_CXX_LIBS
Cflags: -I\${includedir}
EOF

  DAVS2_PKG_VERSION="$(PKG_CONFIG_PATH="$DAVS2_INSTALL_ROOT/lib/pkgconfig" "$PKG_CONFIG_BIN" --modversion davs2 || true)"
  echo "Detected davs2 pkg-config version: ${DAVS2_PKG_VERSION:-unknown}"
  if ! PKG_CONFIG_PATH="$DAVS2_INSTALL_ROOT/lib/pkgconfig" "$PKG_CONFIG_BIN" --exists 'davs2 >= 1.6.0'; then
    echo "davs2 pkg-config version requirement (>= 1.6.0) is not satisfied" >&2
    exit 1
  fi

  if [[ ! -f "$DAVS2_INSTALL_ROOT/lib/libdavs2.a" ]]; then
    echo "Static libdavs2 archive was not produced" >&2
    exit 1
  fi

  if find "$DAVS2_INSTALL_ROOT" -type f \( -name 'libdavs2*.dll' -o -name 'davs2*.dll' \) | grep -q .; then
    echo "Dynamic libdavs2 artifacts were produced unexpectedly" >&2
    exit 1
  fi
fi

# 将 libass 及字体、排版依赖静态合入 avfilter，并导出字幕公开接口。
PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_subtitle_runtime.sh" windows "$WORK_ROOT" "$CPU_COUNT"
bash "$SCRIPT_DIR/embed_libass.sh" "$SOURCE_DIR" "$SUBTITLE_INSTALL_ROOT"
PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_disc_runtime.sh" windows "$LICENSE_FLAVOR" "$WORK_ROOT" "$CPU_COUNT"
bash "$SCRIPT_DIR/embed_discs.sh" "$SOURCE_DIR" "$DISC_INSTALL_ROOT" "$LICENSE_FLAVOR"

PKG_CONFIG_BIN="$PKG_CONFIG_BIN" bash "$SCRIPT_DIR/build_encoder_runtime.sh" windows "$LICENSE_FLAVOR" "$WORK_ROOT" "$CPU_COUNT" win64
source "$ENCODER_INSTALL_ROOT/ffmpeg-options.sh"
bash "$SCRIPT_DIR/build_hwaccel_runtime.sh" windows "$WORK_ROOT" "$CPU_COUNT" win64
source "$HWACCEL_INSTALL_ROOT/ffmpeg-options.sh"

PKG_CONFIG_PATH_ENTRIES=("$ENCODER_INSTALL_ROOT/lib/pkgconfig" "$HWACCEL_INSTALL_ROOT/lib/pkgconfig" "$UAVS3D_INSTALL_ROOT/lib/pkgconfig" "$SUBTITLE_INSTALL_ROOT/lib/pkgconfig" "$DISC_INSTALL_ROOT/lib/pkgconfig")
CPPFLAGS_ENTRIES=("-I$ENCODER_INSTALL_ROOT/include" "-I$UAVS3D_INSTALL_ROOT/include")

if [[ "$ENABLE_LIBDAVS2" == true ]]; then
  PKG_CONFIG_PATH_ENTRIES+=("$DAVS2_INSTALL_ROOT/lib/pkgconfig")
  CPPFLAGS_ENTRIES+=("-I$DAVS2_INSTALL_ROOT/include")
fi

export PKG_CONFIG_PATH="$(IFS=:; echo "${PKG_CONFIG_PATH_ENTRIES[*]}")${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export CPPFLAGS="${CPPFLAGS_ENTRIES[*]}${CPPFLAGS:+ $CPPFLAGS}"
export LDFLAGS="-L$ENCODER_INSTALL_ROOT/lib${LDFLAGS:+ $LDFLAGS}"

# 统一处理所有依赖的线程链接参数，避免新编码库的 -lpthread 抢先引入导入库。
export FFMPEG_PKG_CONFIG_BIN="$PKG_CONFIG_BIN"
export FFMPEG_TARGET_ARCH="$FF_PKG_CONFIG_ARCH"
PKG_CONFIG_BIN="$SCRIPT_DIR/pkg_config_windows_static.sh"
ENCODER_LINK_PACKAGES=(vpx aom opus SvtAv1Enc dav1d)
if [[ "$LICENSE_FLAVOR" == gpl ]]; then
  ENCODER_LINK_PACKAGES+=(x264 x265)
fi
ENCODER_LINK_PACKAGES+=(vpl)
encoder_link_options="$("$PKG_CONFIG_BIN" --static --libs "${ENCODER_LINK_PACKAGES[@]}")"
read -r -a encoder_link_flags <<< "$encoder_link_options"
verify_static_linkage "${encoder_link_flags[@]}"

# MinGW disables static archives whenever shared libraries are enabled.
# Duplicate the prepared source before either configure can write build files.
STATIC_SOURCE_DIR="$SOURCE_ROOT/ffmpeg-static-$FFMPEG_VERSION"
rm -rf "$STATIC_SOURCE_DIR"
cp -R "$SOURCE_DIR" "$STATIC_SOURCE_DIR"

CONFIGURE_FLAGS=(
  --arch=x86_64
  --target-os=mingw32
  --cc="$WIN_CC"
  --cxx="$WIN_CXX"
  --ar=ar
  --nm=nm
  # mingw32 分支强制 ranlib=:，且禁用程序后 windres 不会被调用；x64 保留原有显式参数。
  --ranlib=ranlib
  --windres=windres
  --pkg-config="$PKG_CONFIG_BIN"
  --pkg-config-flags=--static
  --disable-network
  --disable-doc
  --disable-debug
  --disable-autodetect
  --enable-libass
  --enable-libbluray
  --enable-filter=ass,subtitles
  --disable-ffplay
  --disable-devices
  --disable-avdevice
  --enable-d3d11va
  --enable-dxva2
  "--extra-ldflags=${STATIC_RUNTIME_FLAGS[*]}"
  "--extra-libs=$STATIC_CXX_LIBS"
)

if [[ "$LICENSE_FLAVOR" == "gpl" ]]; then
  CONFIGURE_FLAGS+=(--enable-gpl --enable-version3 --enable-libdvdread --enable-libdvdnav)
fi

CONFIGURE_FLAGS+=("${SOFTWARE_ENCODER_FLAGS[@]}" "${HARDWARE_FLAGS[@]}")
CONFIGURE_FLAGS+=(--enable-libuavs3d)
if [[ "$ENABLE_LIBDAVS2" == true ]]; then
  CONFIGURE_FLAGS+=(--enable-libdavs2)
fi

require_config_enabled() {
  local config_file="$1"
  local config_name="$2"

  if ! grep -q "^#define CONFIG_${config_name} 1$" "$config_file"; then
    echo "Required FFmpeg configuration was not enabled: CONFIG_${config_name}" >&2
    exit 1
  fi
}

build_ffmpeg() (
  build_source="$1"
  build_prefix="$2"
  shift 2
  cd "$build_source"

  if ! ./configure --prefix="$build_prefix" "${CONFIGURE_FLAGS[@]}" "$@"; then
    if [[ -f ffbuild/config.log ]]; then
      echo "===== $build_source/ffbuild/config.log (tail 400) =====" >&2
      tail -n 400 ffbuild/config.log >&2
    else
      echo "ffbuild/config.log was not generated" >&2
    fi
    exit 1
  fi

  for config_name in D3D11VA DXVA2; do
    require_config_enabled config.h "$config_name"
  done

  for config_name in \
    H264_D3D11VA_HWACCEL \
    H264_DXVA2_HWACCEL \
    HEVC_D3D11VA_HWACCEL \
    HEVC_DXVA2_HWACCEL; do
    require_config_enabled config_components.h "$config_name"
  done

  bash "$SCRIPT_DIR/verify_encoder_config.sh" config_components.h "$SOFTWARE_ENCODERS${HARDWARE_ENCODERS:+,$HARDWARE_ENCODERS}" "$HARDWARE_CONFIG"
  make -j"$CPU_COUNT"
  make install
)

# ---------------------------------------------------------------------------
# Shared branch: DLLs plus CLI programs linked against those DLLs.
# ---------------------------------------------------------------------------
SHARED_BUILD_FLAGS=(--enable-shared --disable-static --enable-ffmpeg --enable-ffprobe)
build_ffmpeg "$SOURCE_DIR" "$INSTALL_ROOT" "${SHARED_BUILD_FLAGS[@]}"

# DLL 文件名带 soname 主版本号，随 FFmpeg 版本变化，因此按实际安装产物动态收集。
mapfile -t LIBRARY_NAMES < <(
    find "$INSTALL_ROOT/bin" -maxdepth 1 -type f -name '*.dll' -printf '%f\n' | LC_ALL=C sort
)
if [[ ${#LIBRARY_NAMES[@]} -eq 0 ]]; then
  echo "No shared FFmpeg libraries were installed under $INSTALL_ROOT/bin" >&2
  exit 1
fi

# 既拦住少装库，也拦住多出意外 DLL。
# 期望值与实际值都归一化为 C locale 下的有序集合后按集合比较，
# 避免硬编码顺序与 sort 结果不一致造成误报；失败时直接报告缺失/多余的库。
expected_library_names=(avcodec avfilter avformat swresample swscale avutil)
expected_library_set="$( printf '%s\n' "${expected_library_names[@]}" | LC_ALL=C sort -u )"
actual_library_set="$( printf '%s\n' "${LIBRARY_NAMES[@]}" | sed -E 's/-[0-9]+\.dll$//' | LC_ALL=C sort -u )"
if [[ "$actual_library_set" != "$expected_library_set" ]]; then
    echo "Unexpected FFmpeg shared library set." >&2
    echo "Missing libraries:" >&2
    comm -23 <(printf '%s\n' "$expected_library_set") <(printf '%s\n' "$actual_library_set") \
        | sed 's/^/  - /' >&2
    echo "Unexpected libraries:" >&2
    comm -13 <(printf '%s\n' "$expected_library_set") <(printf '%s\n' "$actual_library_set") \
        | sed 's/^/  + /' >&2
    echo "Installed DLLs:" >&2
    printf '  %s\n' "${LIBRARY_NAMES[@]}" >&2
    exit 1
fi



for library_name in "${LIBRARY_NAMES[@]}"; do
  source_path="$INSTALL_ROOT/bin/$library_name"
  if [[ ! -f "$source_path" ]]; then
    echo "Missing expected FFmpeg runtime library: $library_name" >&2
    exit 1
  fi

  cp -L "$source_path" "$RUNTIME_ROOT/$library_name"
  chmod u+w "$RUNTIME_ROOT/$library_name"
done

for program_name in "${PROGRAM_NAMES[@]}"; do
  source_path="$INSTALL_ROOT/bin/$program_name"
  if [[ ! -f "$source_path" ]]; then
    echo "Missing expected FFmpeg CLI program: $program_name" >&2
    exit 1
  fi

  cp -L "$source_path" "$RUNTIME_ROOT/$program_name"
  chmod u+w "$RUNTIME_ROOT/$program_name"
done

verify_runtime_dependencies "$RUNTIME_ROOT" "shared package"
write_manifest "$RUNTIME_ROOT/manifest.txt" "shared (CLI linked against bundled DLLs)" \
  "--prefix=$INSTALL_ROOT" "${CONFIGURE_FLAGS[@]}" "${SHARED_BUILD_FLAGS[@]}"

# ---------------------------------------------------------------------------
# Static branch: independent build tree, self-contained CLI programs.
# ---------------------------------------------------------------------------
STATIC_BUILD_FLAGS=(--disable-shared --enable-static --enable-ffmpeg --enable-ffprobe)
build_ffmpeg "$STATIC_SOURCE_DIR" "$STATIC_INSTALL_ROOT" "${STATIC_BUILD_FLAGS[@]}"

rm -rf "$STATIC_PACKAGE_ROOT"
mkdir -p "$STATIC_PACKAGE_ROOT"

for program_name in "${PROGRAM_NAMES[@]}"; do
  source_path="$STATIC_INSTALL_ROOT/bin/$program_name"
  if [[ ! -f "$source_path" ]]; then
    echo "Expected CLI program missing after static build: $program_name" >&2
    exit 1
  fi

  cp -L "$source_path" "$STATIC_PACKAGE_ROOT/$program_name"
  chmod u+w "$STATIC_PACKAGE_ROOT/$program_name"
done

verify_runtime_dependencies "$STATIC_PACKAGE_ROOT" "static package"
write_manifest "$STATIC_PACKAGE_ROOT/manifest.txt" "static (self-contained CLI)" \
  "--prefix=$STATIC_INSTALL_ROOT" "${CONFIGURE_FLAGS[@]}" "${STATIC_BUILD_FLAGS[@]}"

echo "Shared package staged at: $RUNTIME_ROOT"
echo "Static package staged at: $STATIC_PACKAGE_ROOT"
