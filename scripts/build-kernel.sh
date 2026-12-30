#!/usr/bin/env bash
#
# build-kernel.sh - build the Xiaomi SM8250 kernel (Poco F3 / Redmi K40 /
# Mi 11X) from the android_kernel_xiaomi_sm8250 repository (lineage-24.0
# branch, kernel 4.19), outside of a full Android tree.
#
# What it does:
#   1. Downloads the pinned clang toolchain (r416183b, as referenced by
#      build.config.common) from AOSP prebuilts if it is not present yet.
#   2. Generates the device configuration: vendor/kona-perf_defconfig plus
#      the vendor fragments used by the LineageOS alioth device.
#   3. Builds Image, Image.gz, DTBs and modules.
#
# Usage:
#   ./build-kernel.sh                    # full build (alioth configuration)
#   ./build-kernel.sh -j 8               # build with 8 jobs
#   ./build-kernel.sh --clean            # wipe out/ and rebuild from scratch
#   ./build-kernel.sh --config-only      # only generate .config
#   ./build-kernel.sh --fragment <path>  # add an extra config fragment
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "$SCRIPT_DIR")"

KERNEL_DIR="${KERNEL_DIR:-$REPO_DIR/../android_kernel_xiaomi_sm8250}"
OUT_DIR="${OUT_DIR:-$REPO_DIR/out}"
TOOLCHAIN_DIR="${TOOLCHAIN_DIR:-$REPO_DIR/toolchain}"

CLANG_VERSION="clang-r416183b"
CLANG_REPO="https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86"
# branches that may contain the pinned clang (tried in order)
CLANG_BRANCHES=("android12-release" "android13-release" "android11-release" "main")

DEFCONFIG="vendor/kona-perf_defconfig"
# Full alioth configuration: BoardConfigCommon.mk + the device BoardConfig.mk
FRAGMENTS=(
    "arch/arm64/configs/vendor/debugfs.config"
    "arch/arm64/configs/vendor/xiaomi/sm8250-common.config"
    "arch/arm64/configs/vendor/xiaomi/alioth.config"
)

JOBS="$(nproc)"
CLEAN=false
CONFIG_ONLY=false
EXTRA_FRAGMENTS=()

usage() {
    sed -n '3,21p' "$0" | sed 's/^# \{0,1\}//'
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -j|--jobs)       JOBS="$2"; shift 2 ;;
        --defconfig)     DEFCONFIG="$2"; shift 2 ;;
        --fragment)      EXTRA_FRAGMENTS+=("$2"); shift 2 ;;
        --out)           OUT_DIR="$2"; shift 2 ;;
        --kernel-dir)    KERNEL_DIR="$2"; shift 2 ;;
        --clean)         CLEAN=true; shift ;;
        --config-only)   CONFIG_ONLY=true; shift ;;
        -h|--help)       usage ;;
        *) echo "Unknown option: $1" >&2; usage 1 ;;
    esac
done

log() { echo -e "\x1b[1;32m==>\x1b[0m $*"; }
die() { echo -e "\x1b[1;31merror:\x1b[0m $*" >&2; exit 1; }

# ---------------------------------------------------------------- checks
command -v git  >/dev/null || die "git is required"
command -v make >/dev/null || die "make is required"
[[ -d "$KERNEL_DIR/.git" || -f "$KERNEL_DIR/Makefile" ]] || die "kernel source not found in $KERNEL_DIR"

# bc is needed to generate include/generated/timeconst.h
if ! command -v bc >/dev/null; then
    log "bc not found - trying to install it..."
    if command -v pacman >/dev/null; then
        sudo -n pacman -S --needed bc || die "install bc manually: sudo pacman -S bc"
    elif command -v apt-get >/dev/null; then
        sudo -n apt-get install -y bc || die "install bc manually: sudo apt-get install bc"
    else
        die "install the bc package"
    fi
fi

# clang 12 (r416183b) does not know the -Wno-unaligned-access flag added by
# scripts/Makefile.extrawarn, and the kernel enables
# -Werror=unknown-warning-option. Downgrade that error back to a warning.
EXTRA_KCFLAGS="-Wno-error=unknown-warning-option"

# scripts/extract-cert (required by CONFIG_SYSTEM_TRUSTED_KEYRING=y) uses the
# ENGINE_* API removed from OpenSSL 4.x. If the system libcrypto lacks those
# symbols, link against libcrypto.so.3 instead (when available).
EXTRA_HOSTLDLIBS=""
check_extract_cert() {
    [[ "$(sed -n 's/^CONFIG_SYSTEM_TRUSTED_KEYRING=y$/y/p' "$OUT_DIR/.config")" == "y" ]] || return 0
    local libdir soname
    libdir="$(pkg-config --variable=libdir libcrypto 2>/dev/null)"
    [[ -n "$libdir" ]] || libdir="/usr/lib"
    if nm -D "$libdir/libcrypto.so" 2>/dev/null | grep -q ENGINE_load_builtin_engines; then
        return 0  # nothing to do
    fi
    for soname in libcrypto.so.3 libcrypto.so.1.1; do
        if [[ -e "$libdir/$soname" ]]; then
            log "libcrypto without ENGINE API - linking extract-cert against $soname"
            EXTRA_HOSTLDLIBS="HOSTLDLIBS_extract-cert=-l:$soname"
            return 0
        fi
    done
    die "no libcrypto with ENGINE API found (required by CONFIG_SYSTEM_TRUSTED_KEYRING)"
}

# ---------------------------------------------------------------- clang
CLANG_BIN="$TOOLCHAIN_DIR/$CLANG_VERSION/bin"

fetch_clang() {
    local branch
    for branch in "${CLANG_BRANCHES[@]}"; do
        log "Looking for $CLANG_VERSION in branch $branch..."
        rm -rf "$TOOLCHAIN_DIR/.clang-repo"
        if ! git clone --depth 1 --filter=blob:none --no-checkout \
                --branch "$branch" "$CLANG_REPO" "$TOOLCHAIN_DIR/.clang-repo" 2>/dev/null; then
            continue
        fi
        if git -C "$TOOLCHAIN_DIR/.clang-repo" ls-tree --name-only HEAD -- "$CLANG_VERSION" | grep -q .; then
            log "Found $CLANG_VERSION in branch $branch, downloading (a few hundred MB)..."
            git -C "$TOOLCHAIN_DIR/.clang-repo" sparse-checkout init --cone
            git -C "$TOOLCHAIN_DIR/.clang-repo" sparse-checkout set "$CLANG_VERSION"
            git -C "$TOOLCHAIN_DIR/.clang-repo" checkout
            mkdir -p "$TOOLCHAIN_DIR"
            mv "$TOOLCHAIN_DIR/.clang-repo/$CLANG_VERSION" "$TOOLCHAIN_DIR/$CLANG_VERSION"
            rm -rf "$TOOLCHAIN_DIR/.clang-repo"
            return 0
        fi
    done
    rm -rf "$TOOLCHAIN_DIR/.clang-repo"
    return 1
}

if [[ ! -x "$CLANG_BIN/clang" ]]; then
    log "clang $CLANG_VERSION not found in $TOOLCHAIN_DIR"
    fetch_clang || die "failed to download $CLANG_VERSION (access to android.googlesource.com is required)"
fi

export PATH="$CLANG_BIN:$PATH"
clang --version | head -1

# ---------------------------------------------------------------- clean
if $CLEAN; then
    log "Cleaning $OUT_DIR"
    rm -rf "$OUT_DIR"
fi
mkdir -p "$OUT_DIR"

# ---------------------------------------------------------------- config
log "Generating config: $DEFCONFIG + fragments"
make -C "$KERNEL_DIR" O="$OUT_DIR" ARCH=arm64 LLVM=1 KCFLAGS="$EXTRA_KCFLAGS" "$DEFCONFIG"

log "Merging config fragments"
(
    cd "$OUT_DIR"
    KCONFIG_CONFIG="$OUT_DIR/.config" \
        "$KERNEL_DIR/scripts/kconfig/merge_config.sh" -m -O "$OUT_DIR" \
        "$OUT_DIR/.config" "${FRAGMENTS[@]/#/$KERNEL_DIR/}" "${EXTRA_FRAGMENTS[@]+"${EXTRA_FRAGMENTS[@]}"}"
)
make -C "$KERNEL_DIR" O="$OUT_DIR" ARCH=arm64 LLVM=1 KCFLAGS="$EXTRA_KCFLAGS" olddefconfig

if $CONFIG_ONLY; then
    log "Done: $OUT_DIR/.config"
    exit 0
fi

check_extract_cert

# ---------------------------------------------------------------- build
log "Building Image, Image.gz, dtbs and modules (-j$JOBS)"
make -C "$KERNEL_DIR" O="$OUT_DIR" ARCH=arm64 LLVM=1 KCFLAGS="$EXTRA_KCFLAGS" $EXTRA_HOSTLDLIBS -j"$JOBS" \
    Image Image.gz dtbs modules

# ---------------------------------------------------------------- summary
BOOT_DIR="$OUT_DIR/arch/arm64/boot"
echo
log "Build finished. Artifacts:"
echo "  Kernel image : $BOOT_DIR/Image"
echo "  Image.gz     : $BOOT_DIR/Image.gz"
echo "  vmlinux      : $OUT_DIR/vmlinux"
echo "  System.map   : $OUT_DIR/System.map"
echo "  DTB          : $BOOT_DIR/dts/vendor/qcom/*.dtb / *.dtbo (alioth-sm8250-overlay.dtbo)"
echo "  Modules (.ko): inside $OUT_DIR (e.g. drivers/, techpack/)"
echo
echo "boot.img needs Image (+ dtb); modules go to vendor/lib/modules."