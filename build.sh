#!/usr/bin/env bash
set -euo pipefail

# Build and tools are at the bottom of this file.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# These paths must be set before running the build
KERNEL_SRC="${KERNEL_SRC:-/home/arch/android/kernel/xiaomi/sm7435}"
DEVTREE_SRC="${DEVTREE_SRC:-/home/arch/android/kernel/xiaomi/sm7435-devicetrees}"
EXT_SRC="${EXT_SRC:-/home/arch/android/kernel/xiaomi/sm7435-modules}"
CLANG_BIN="${CLANG_BIN:-/home/arch/android/prebuilts/clang/host/linux-x86/clang-r563880c/bin}"
CLANG_LIB="${CLANG_LIB:-/home/arch/android/prebuilts/clang/host/linux-x86/clang-r563880c/lib}"
KERNEL_BUILD_TOOLS="${KERNEL_BUILD_TOOLS:-/home/arch/android/prebuilts/kernel-build-tools/linux-x86}"
RUST_BIN="${RUST_BIN:-/home/arch/android/prebuilts/rust-toolchain/linux-x86/1.93.1/bin}"
CLANG_TOOLS_BIN="${CLANG_TOOLS_BIN:-/home/arch/android/prebuilts/clang-tools/linux-x86/bin}"


## Build settings
BUILD_ROOT="${BUILD_ROOT:-/tmp/garnet-ak3-build}"
JOBS="${JOBS:-$(nproc)}"
CLEAN="${CLEAN:-0}"
# Stock garnet AVB/DTBO parameters: update them if ROM or partition changes
DTBO_PARTITION_SIZE="${DTBO_PARTITION_SIZE:-25165824}"
AVB_SALT="${AVB_SALT:-ff2f4d6052ac87fa783080d4afd9304032bb5150f8f75d9edb69666dd727cf2be19a17b6cd7697b1c0043c751b787076f1a19dd97df88a94a5f295bec0e00fe3}"
AVB_FINGERPRINT="${AVB_FINGERPRINT:-Redmi/lineage_garnet/garnet:17/CP2A.260605.016/eng.arch:userdebug/test-keys}"

die() {
  echo "$*" >&2
  exit 1
}

for path in "$KERNEL_SRC" "$DEVTREE_SRC" "$EXT_SRC" "$CLANG_BIN" "$CLANG_LIB" "$KERNEL_BUILD_TOOLS" "$RUST_BIN" "$CLANG_TOOLS_BIN"; do
  [ -d "$path" ] || die "Missing directory: $path"
done

KERNEL_SRC="$(cd "$KERNEL_SRC" && pwd -P)"
DEVTREE_SRC="$(cd "$DEVTREE_SRC" && pwd -P)"
EXT_SRC="$(cd "$EXT_SRC" && pwd -P)"
CLANG_BIN="$(cd "$CLANG_BIN" && pwd -P)"
CLANG_LIB="$(cd "$CLANG_LIB" && pwd -P)"
KERNEL_BUILD_TOOLS="$(cd "$KERNEL_BUILD_TOOLS" && pwd -P)"
RUST_BIN="$(cd "$RUST_BIN" && pwd -P)"
CLANG_TOOLS_BIN="$(cd "$CLANG_TOOLS_BIN" && pwd -P)"

[ -d "$KERNEL_SRC/arch/arm64/boot/dts/vendor" ] || die "Missing DTS symlink in kernel source"
[ "$(realpath "$KERNEL_SRC/arch/arm64/boot/dts/vendor")" = "$DEVTREE_SRC" ] || die "Kernel DTS symlink does not point to DEVTREE_SRC"

for file in \
  "$KERNEL_SRC/arch/arm64/configs/gki_defconfig" \
  "$KERNEL_SRC/arch/arm64/configs/vendor/parrot_GKI.config" \
  "$KERNEL_SRC/arch/arm64/configs/vendor/garnet_GKI.config" \
  "$KERNEL_SRC/arch/arm64/configs/vendor/debugfs.config" \
  "$KERNEL_SRC/modules.list.msm.parrot" \
  "$KERNEL_SRC/modules.vendor_blocklist.msm.parrot" \
  "$SCRIPT_DIR/build-data/modules.list.first_stage" \
  "$SCRIPT_DIR/build-data/modules.list.second_stage" \
  "$SCRIPT_DIR/build-data/modules.list.vendor_dlkm" \
  "$SCRIPT_DIR/build-data/external-modules.list" \
  "$SCRIPT_DIR/build-tools/merge_dtbs.py" \
  "$SCRIPT_DIR/build-tools/avb/avbtool.py" \
  "$SCRIPT_DIR/build-tools/utilities/wrapper.zip" \
  "$SCRIPT_DIR/mkdtboimg.py"; do
  [ -f "$file" ] || die "Missing file: $file"
done

command -v zip >/dev/null 2>&1 || die "missing zip"
command -v unzip >/dev/null 2>&1 || die "missing unzip"

BUILD_ROOT="$(realpath -m "$BUILD_ROOT")"
case "$BUILD_ROOT" in
  "$SCRIPT_DIR"|"$SCRIPT_DIR"/*) die "BUILD_ROOT must be outside $SCRIPT_DIR" ;;
esac

if [ -z "${OUT_ZIP:-}" ]; then
  # Default final zip, always outside the repository
  OUT_ZIP="$BUILD_ROOT/garnet-AnyKernel3.zip"
fi
OUT_ZIP="$(realpath -m "$OUT_ZIP")"
case "$OUT_ZIP" in
  "$SCRIPT_DIR"|"$SCRIPT_DIR"/*) die "OUT_ZIP must be outside $SCRIPT_DIR" ;;
esac

OUT_ZIP_DIR="$(dirname "$OUT_ZIP")"
OUT_ZIP_BASENAME="$(basename "$OUT_ZIP")"

if [ -z "${AK3_ZIP_NAME:-}" ]; then
  case "$OUT_ZIP_BASENAME" in
    garnet-*.zip) AK3_ZIP_NAME="$OUT_ZIP_BASENAME" ;;
    *) AK3_ZIP_NAME="garnet-AnyKernel3.zip" ;;
  esac
fi
[ "$AK3_ZIP_NAME" = "$(basename "$AK3_ZIP_NAME")" ] || die "AK3_ZIP_NAME must be a file name: $AK3_ZIP_NAME"
case "$AK3_ZIP_NAME" in
  garnet-*.zip) ;;
  *) die "AK3_ZIP_NAME must match garnet-*.zip: $AK3_ZIP_NAME" ;;
esac

mkdir -p "$BUILD_ROOT"
KERNEL_OBJ="$BUILD_ROOT/KERNEL_OBJ"
DTB_OBJ="$BUILD_ROOT/DTB_OBJ"
TOOLS_BIN="$BUILD_ROOT/bin"
MODULES_INSTALL="$BUILD_ROOT/modules_install"
DEPMOD_ROOT="$BUILD_ROOT/depmod"
STAGE="$BUILD_ROOT/stage"
WRAPPER_STAGE="$BUILD_ROOT/wrapper_stage"
WRAPPER_TEMPLATE="$SCRIPT_DIR/build-tools/utilities/wrapper.zip"
TMP_AK3_ZIP="$BUILD_ROOT/.garnet-ak3-inner.zip.tmp"
TMP_WRAPPER_ZIP="$OUT_ZIP_DIR/.${OUT_ZIP_BASENAME}.tmp"
mkdir -p "$OUT_ZIP_DIR"

if [ "$CLEAN" = "1" ] || [ "$CLEAN" = "true" ]; then
  rm -rf "$KERNEL_OBJ" "$DTB_OBJ" "$TOOLS_BIN" "$MODULES_INSTALL" "$DEPMOD_ROOT" "$STAGE" "$WRAPPER_STAGE" "$BUILD_ROOT/sm7435-modules" "$BUILD_ROOT/sm7435"
fi
rm -rf "$TOOLS_BIN" "$MODULES_INSTALL" "$DEPMOD_ROOT" "$STAGE" "$WRAPPER_STAGE"
rm -f "$TMP_AK3_ZIP" "$TMP_WRAPPER_ZIP"
mkdir -p "$TOOLS_BIN" "$MODULES_INSTALL" "$DEPMOD_ROOT" "$STAGE"

export PATH="$TOOLS_BIN:$CLANG_BIN:$KERNEL_BUILD_TOOLS/bin:$RUST_BIN:$CLANG_TOOLS_BIN:$PATH"
export LD_LIBRARY_PATH="$CLANG_LIB:$KERNEL_BUILD_TOOLS/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export HOSTCFLAGS="-I$KERNEL_BUILD_TOOLS/include"
export HOSTLDFLAGS="-Wl,-rpath,$KERNEL_BUILD_TOOLS/lib64 -L$KERNEL_BUILD_TOOLS/lib64 -fuse-ld=lld --rtlib=compiler-rt"
export KBUILD_BUILD_USER="${KBUILD_BUILD_USER:-nobody}"
export KBUILD_BUILD_HOST="${KBUILD_BUILD_HOST:-android-build}"

kernel_make() {
  local obj="$1"
  shift
  make -C "$KERNEL_SRC" \
    O="$obj" \
    ARCH=arm64 \
    LLVM=1 \
    LLVM_IAS=1 \
    CC=clang \
    LD=ld.lld \
    CROSS_COMPILE=aarch64-linux-gnu- \
    CLANG_TRIPLE=aarch64-linux-gnu- \
    TARGET_PRODUCT=garnet \
    LOCALVERSION=+ \
    -j"$JOBS" \
    "$@"
}

EXT_REL="$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$EXT_SRC" "$KERNEL_SRC")"

ext_make() {
  local mod="$1"
  shift
  make -C "$EXT_SRC/$mod" \
    M="$EXT_REL/$mod" \
    KERNEL_SRC="$KERNEL_SRC" \
    OUT_DIR="$KERNEL_OBJ" \
    O="$KERNEL_OBJ" \
    ARCH=arm64 \
    LLVM=1 \
    LLVM_IAS=1 \
    CC=clang \
    LD=ld.lld \
    CROSS_COMPILE=aarch64-linux-gnu- \
    CLANG_TRIPLE=aarch64-linux-gnu- \
    TARGET_PRODUCT=garnet \
    LOCALVERSION=+ \
    -j"$JOBS" \
    "$@"
}

build_host_tools() {
  local dtc_dir="$SCRIPT_DIR/build-tools/dtc"
  local prog
  for prog in fdtget fdtput fdtoverlay fdtoverlaymerge; do
    gcc -O2 -DNO_YAML -I"$dtc_dir" -I"$dtc_dir/libfdt" \
      -o "$TOOLS_BIN/$prog" \
      "$dtc_dir/$prog.c" \
      "$dtc_dir/util.c" \
      "$dtc_dir"/libfdt/*.c
  done
}

configure_kernel() {
  local cfg
  mkdir -p "$KERNEL_OBJ"
  cp "$KERNEL_SRC/arch/arm64/configs/gki_defconfig" "$KERNEL_OBJ/.config"
  kernel_make "$KERNEL_OBJ" olddefconfig
  for cfg in vendor/parrot_GKI.config vendor/garnet_GKI.config vendor/debugfs.config; do
    (
      cd "$KERNEL_OBJ"
      bash "$KERNEL_SRC/scripts/kconfig/merge_config.sh" -m -O "$KERNEL_OBJ" "$KERNEL_OBJ/.config" "$KERNEL_SRC/arch/arm64/configs/$cfg"
    )
    kernel_make "$KERNEL_OBJ" olddefconfig
  done
}

build_kernel_and_modules() {
  local mod
  mapfile -t EXT_MODULES < <(awk 'NF && $1 !~ /^#/ {print $1}' "$SCRIPT_DIR/build-data/external-modules.list")
  [ "${#EXT_MODULES[@]}" -gt 0 ] || die "No external modules listed"

  configure_kernel
  kernel_make "$KERNEL_OBJ" prepare
  KERNEL_RELEASE="$(cat "$KERNEL_OBJ/include/config/kernel.release")"
  [ -n "$KERNEL_RELEASE" ] || die "Empty kernel release"
  echo "Kernel release: $KERNEL_RELEASE"

  kernel_make "$KERNEL_OBJ" Image modules
  kernel_make "$KERNEL_OBJ" INSTALL_MOD_PATH="$MODULES_INSTALL" INSTALL_MOD_STRIP=1 modules_install

  for mod in "${EXT_MODULES[@]}"; do
    [ -d "$EXT_SRC/$mod" ] || die "Missing external module: $mod"
    ext_make "$mod"
    ext_make "$mod" INSTALL_MOD_PATH="$MODULES_INSTALL" INSTALL_MOD_STRIP=1 KERNEL_UAPI_HEADERS_DIR="$KERNEL_OBJ" modules_install
  done

  FINAL_RELEASE="$(cat "$KERNEL_OBJ/include/config/kernel.release")"
  [ "$FINAL_RELEASE" = "$KERNEL_RELEASE" ] || die "Kernel release changed during build"
}

run_depmod() {
  local root="$1"
  local label="$2"
  local err="$DEPMOD_ROOT/$label.err"
  if ! "$KERNEL_BUILD_TOOLS/bin/depmod" -ae -F "$KERNEL_OBJ/System.map" -b "$root" 0.0 2>"$err"; then
    cat "$err" >&2
    die "depmod failed for $label"
  fi
  cat "$err" >&2
  if grep -q "needs unknown symbol" "$err"; then
    die "Kernel modules in $label need unknown symbols"
  fi
}

stage_modules() {
  local modules_release="$MODULES_INSTALL/lib/modules/$KERNEL_RELEASE"
  local modules_dir="$STAGE/modules/vendor/lib/modules"
  local vr_dir="$STAGE/vendor_ramdisk/lib/modules"
  local vr_depmod="$DEPMOD_ROOT/vendor_ramdisk"
  local dlkm_depmod="$DEPMOD_ROOT/vendor_dlkm"
  local m name ko dups
  local -a all_ko kernel_modules first_extra second_modules vendor_dlkm_modules first_modules

  mapfile -t all_ko < <(find "$modules_release" -type f -name '*.ko' | LC_ALL=C sort)
  [ "${#all_ko[@]}" -gt 0 ] || die "No installed kernel modules found"

  dups="$(for ko in "${all_ko[@]}"; do printf '%s\n' "${ko##*/}"; done | LC_ALL=C sort | uniq -d)"
  [ -z "$dups" ] || die "Duplicate installed kernel modules: $dups"

  mapfile -t kernel_modules < <(awk 'NF && $1 !~ /^#/ {print $1}' "$KERNEL_SRC/modules.list.msm.parrot")
  mapfile -t first_extra < <(awk 'NF && $1 !~ /^#/ {print $1}' "$SCRIPT_DIR/build-data/modules.list.first_stage")
  mapfile -t second_modules < <(awk 'NF && $1 !~ /^#/ {print $1}' "$SCRIPT_DIR/build-data/modules.list.second_stage")
  mapfile -t vendor_dlkm_modules < <(awk 'NF && $1 !~ /^#/ {print $1}' "$SCRIPT_DIR/build-data/modules.list.vendor_dlkm")
  first_modules=("${kernel_modules[@]}" "${first_extra[@]}")

  mkdir -p "$modules_dir" "$vr_dir"
  cp -p "${all_ko[@]}" "$modules_dir/"

  : > "$vr_dir/modules.load"
  for m in "${first_modules[@]}"; do
    name="${m%.ko}"
    [ -f "$modules_dir/$name.ko" ] || die "First-stage module not found: $name.ko"
    cp -p "$modules_dir/$name.ko" "$vr_dir/$name.ko"
    printf '%s\n' "$name" >> "$vr_dir/modules.load"
  done
  for m in "${second_modules[@]}"; do
    name="${m%.ko}"
    [ -f "$modules_dir/$name.ko" ] || die "Second-stage module not found: $name.ko"
    cp -p "$modules_dir/$name.ko" "$vr_dir/$name.ko"
  done
  for m in "${first_modules[@]}" "${second_modules[@]}"; do
    printf '%s\n' "${m%.ko}.ko"
  done > "$vr_dir/modules.load.recovery"

  : > "$modules_dir/modules.load"
  for m in "${second_modules[@]}" "${vendor_dlkm_modules[@]}"; do
    name="${m%.ko}"
    [ -f "$modules_dir/$name.ko" ] || die "Vendor module not found: $name.ko"
    printf '%s\n' "$name" >> "$modules_dir/modules.load"
  done

  awk 'NF' "$KERNEL_SRC/modules.vendor_blocklist.msm.parrot" > "$vr_dir/modules.blocklist"
  cp -p "$vr_dir/modules.blocklist" "$modules_dir/modules.blocklist"

  mkdir -p "$vr_depmod/lib/modules/0.0/lib/modules"
  cp -p "$vr_dir"/*.ko "$vr_depmod/lib/modules/0.0/lib/modules/"
  run_depmod "$vr_depmod" "vendor_ramdisk"
  sed -e 's/\(.*modules.*\):/\/\1:/g' -e 's/ \([^ ]*modules[^ ]*\)/ \/\1/g' "$vr_depmod/lib/modules/0.0/modules.dep" > "$vr_dir/modules.dep"
  cp -p "$vr_depmod/lib/modules/0.0/modules.softdep" "$vr_dir/modules.softdep"
  cp -p "$vr_depmod/lib/modules/0.0/modules.alias" "$vr_dir/modules.alias"

  mkdir -p "$dlkm_depmod/lib/modules/0.0/vendor_dlkm/lib/modules"
  cp -p "$modules_dir"/*.ko "$dlkm_depmod/lib/modules/0.0/vendor_dlkm/lib/modules/"
  run_depmod "$dlkm_depmod" "vendor_dlkm"
  sed -e 's/\(.*modules.*\):/\/\1:/g' -e 's/ \([^ ]*modules[^ ]*\)/ \/\1/g' "$dlkm_depmod/lib/modules/0.0/modules.dep" > "$modules_dir/modules.dep"
  cp -p "$dlkm_depmod/lib/modules/0.0/modules.softdep" "$modules_dir/modules.softdep"
  cp -p "$dlkm_depmod/lib/modules/0.0/modules.alias" "$modules_dir/modules.alias"
}

build_image_dtb_dtbo() {
  local base="$DTB_OBJ/base"
  local out="$DTB_OBJ/out"
  local raw_dtbo="$BUILD_ROOT/dtbo.raw.img"
  local raw_size padded_size
  local -a top_dt dtb_files dtbo_files

  [ -f "$KERNEL_OBJ/arch/arm64/boot/Image" ] || die "Kernel Image not found"
  cp -p "$KERNEL_OBJ/arch/arm64/boot/Image" "$STAGE/Image"

  mkdir -p "$DTB_OBJ"
  cp "$KERNEL_OBJ/.config" "$DTB_OBJ/.config"
  rm -rf "$DTB_OBJ/arch/arm64/boot/dts" "$base" "$out"
  kernel_make "$DTB_OBJ" olddefconfig
  kernel_make "$DTB_OBJ" dtbs

  mkdir -p "$base" "$out"
  shopt -s nullglob
  top_dt=( "$DTB_OBJ"/arch/arm64/boot/dts/vendor/*/*.dtb "$DTB_OBJ"/arch/arm64/boot/dts/vendor/*/*.dtbo )
  shopt -u nullglob
  [ "${#top_dt[@]}" -gt 0 ] || die "No DTB/DTBO outputs found"
  mv "${top_dt[@]}" "$base/"

  PATH="$TOOLS_BIN:$PATH" python3 "$SCRIPT_DIR/build-tools/merge_dtbs.py" --base "$base" --techpack "$DTB_OBJ/arch/arm64/boot/dts/vendor" --out "$out"

  mapfile -t dtb_files < <(find "$out" -maxdepth 1 -type f -name '*.dtb' | LC_ALL=C sort)
  [ "${#dtb_files[@]}" -gt 0 ] || die "No merged DTB files found"
  cat "${dtb_files[@]}" > "$STAGE/dtb"

  mapfile -t dtbo_files < <(find "$out" -maxdepth 1 -type f -name '*.dtbo' | LC_ALL=C sort)
  [ "${#dtbo_files[@]}" -gt 0 ] || die "No merged DTBO files found"
  rm -f "$raw_dtbo"
  python3 "$SCRIPT_DIR/mkdtboimg.py" create "$raw_dtbo" --page_size=4096 "${dtbo_files[@]}"
  cp -p "$raw_dtbo" "$STAGE/dtbo.img"
  raw_size="$(stat -c %s "$STAGE/dtbo.img")"
  padded_size=$(( (raw_size + 4095) / 4096 * 4096 ))
  truncate -s "$padded_size" "$STAGE/dtbo.img"
  python3 "$SCRIPT_DIR/build-tools/avb/avbtool.py" add_hash_footer \
    --image "$STAGE/dtbo.img" \
    --partition_size "$DTBO_PARTITION_SIZE" \
    --salt "$AVB_SALT" \
    --partition_name dtbo \
    --prop "com.android.build.dtbo.fingerprint:$AVB_FINGERPRINT"
}

stage_anykernel_files() {
  cp -p "$SCRIPT_DIR/ak3-loader.sh" "$SCRIPT_DIR/anykernel.sh" "$STAGE/"
  cp -a "$SCRIPT_DIR/META-INF" "$SCRIPT_DIR/patch" "$SCRIPT_DIR/ramdisk" "$STAGE/"
  mkdir -p "$STAGE/tools"
  cp -a "$SCRIPT_DIR/tools/." "$STAGE/tools/"
}

package_zip() {
  rm -rf "$WRAPPER_STAGE"
  mkdir -p "$WRAPPER_STAGE/payload"
  rm -f "$TMP_AK3_ZIP" "$TMP_WRAPPER_ZIP"

  (
    cd "$STAGE"
    zip -rq "$TMP_AK3_ZIP" ak3-loader.sh anykernel.sh dtb dtbo.img Image META-INF modules patch ramdisk tools vendor_ramdisk
  )

  cp -p "$SCRIPT_DIR/anykernel.sh" "$WRAPPER_STAGE/anykernel.sh"
  cp -p "$TMP_AK3_ZIP" "$WRAPPER_STAGE/payload/$AK3_ZIP_NAME"
  cp -p "$WRAPPER_TEMPLATE" "$TMP_WRAPPER_ZIP"
  (
    cd "$WRAPPER_STAGE"
    zip -q "$TMP_WRAPPER_ZIP" anykernel.sh
    zip -0 -q "$TMP_WRAPPER_ZIP" "payload/$AK3_ZIP_NAME"
  )

  if ! unzip -tq "$TMP_WRAPPER_ZIP" >/dev/null; then
    rm -f "$TMP_WRAPPER_ZIP"
    die "zip verification failed"
  fi
  if ! unzip -Z1 "$TMP_WRAPPER_ZIP" | grep -qx 'anykernel.sh'; then
    rm -f "$TMP_WRAPPER_ZIP"
    die "root anykernel.sh missing from wrapper zip"
  fi

  mv -f "$TMP_WRAPPER_ZIP" "$OUT_ZIP"
  rm -f "$TMP_AK3_ZIP"
  echo "$OUT_ZIP"
}

build_host_tools
build_kernel_and_modules
stage_anykernel_files
stage_modules
build_image_dtb_dtbo
package_zip

## required components
#mkdir -p /home/arch/android/kernel/xiaomi \
#  /home/arch/android/prebuilts/clang/host \
#  /home/arch/android/prebuilts/rust-toolchain
#
#git clone --depth 1 --branch garnet-17 \
#  https://github.com/humandroid-2002/android_kernel_xiaomi_sm7435.git \
#  /home/arch/android/kernel/xiaomi/sm7435
#
#git clone --depth 1 --branch garnet-17 \
#  https://github.com/humandroid-2002/android_kernel_xiaomi_sm7435-devicetrees.git \
#  /home/arch/android/kernel/xiaomi/sm7435-devicetrees
#
#git clone --depth 1 --branch garnet-17 \
#  https://github.com/humandroid-2002/android_kernel_xiaomi_sm7435-modules.git \
#  /home/arch/android/kernel/xiaomi/sm7435-modules
#
# Toolchains: AOSP repositories at the revisions pinned by the Lineage 24.0 manifest.
#git clone --depth 1 --branch android-17.0.0_r1 \
#  https://android.googlesource.com/platform/prebuilts/clang/host/linux-x86 \
#  /home/arch/android/prebuilts/clang/host/linux-x86

#git clone --depth 1 --branch main-kernel-2025 \
#  https://android.googlesource.com/kernel/prebuilts/build-tools \
#  /home/arch/android/prebuilts/kernel-build-tools
#
#git clone --depth 1 --branch android-17.0.0_r1 \
#  https://android.googlesource.com/platform/prebuilts/rust-toolchain/linux-x86 \
#  /home/arch/android/prebuilts/rust-toolchain/linux-x86
#
#git clone --depth 1 --branch android-17.0.0_r1 \
#  https://android.googlesource.com/platform/prebuilts/clang-tools \
#  /home/arch/android/prebuilts/clang-tools


## Build commands
# Run from the directory containing this script:
#   cd /home/arch/Scaricati/AnyKernel3
#
# Incremental build (reuses objects already present in BUILD_ROOT):
#   ./build.sh
#
# Clean build (removes objects and staging, then rebuilds from scratch):
#   CLEAN=1 ./build.sh
#
# Clean build with final zip at a custom path:
#   CLEAN=1 OUT_ZIP=/tmp/garnet-AnyKernel3.zip ./build.sh
#
# Build with custom working directory or job count:
#   CLEAN=1 JOBS=8 BUILD_ROOT=/tmp/garnet-build ./build.sh
#
# Build with sources or toolchains at non-default paths:
#   KERNEL_SRC=/path/sm7435 \
#   DEVTREE_SRC=/path/sm7435-devicetrees \
#   EXT_SRC=/path/sm7435-modules \
#   CLANG_BIN=/path/clang/bin \
#   CLANG_LIB=/path/clang/lib \
#   KERNEL_BUILD_TOOLS=/path/kernel-build-tools \
#   RUST_BIN=/path/rust/bin \
#   CLANG_TOOLS_BIN=/path/clang-tools/bin \
#   CLEAN=1 ./build.sh
#
# Default output:
#   /tmp/garnet-ak3-build/garnet-AnyKernel3.zip
