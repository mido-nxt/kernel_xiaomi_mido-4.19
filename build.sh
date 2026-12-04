#!/usr/bin/env bash
# ============================================================
# Start kernel build script (with build log + error.log)
# ============================================================
set -eE

# ----- Config: adjust these to match your setup -----
KERNEL_DIR="$(pwd)"          # assumes this script runs from inside the kernel source tree

# ===== 📝 Logging =====
# out/build-<timestamp>.log : full output of this run
# out/error.log             : created only when the script fails
#
# IMPORTANT: remember whether out/ existed BEFORE we create it for the logs,
# because "out/ exists" is what decides whether the setup stage is skipped.
if [ -d "$KERNEL_DIR/out" ]; then
  OUT_EXISTED=1
else
  OUT_EXISTED=0
fi

LOG_DIR="$KERNEL_DIR/out"
mkdir -p "$LOG_DIR"
RUN_ID="$(date '+%Y%m%d-%H%M%S')"
BUILD_LOG="$LOG_DIR/build-${RUN_ID}.log"
ERROR_LOG="$LOG_DIR/error.log"
rm -f "$ERROR_LOG"

# Send everything (stdout + stderr) to the terminal AND the log file
exec > >(tee -a "$BUILD_LOG") 2>&1

STAGE="init"          # init | setup | config | build | package | upload
FAILED_LINE=""
FAILED_CMD=""

# Remember where the failure happened (runs on every failing command)
trap 'FAILED_LINE=$LINENO; FAILED_CMD=$BASH_COMMAND' ERR

on_exit() {
  local rc=$?
  trap - ERR EXIT
  set +e

  # Success, or the user pressed Ctrl-C: nothing to report
  if [ "$rc" -eq 0 ] || [ "$rc" -eq 130 ]; then
    return 0
  fi

  sleep 1   # let tee flush the last lines into the log

  {
    echo "============================================================"
    echo " BUILD FAILED"
    echo "============================================================"
    echo "Time        : $(date '+%Y-%m-%d %H:%M:%S')"
    echo "Exit code   : $rc"
    echo "Stage       : $STAGE"
    echo "Script line : ${FAILED_LINE:-unknown}"
    echo "Command     : ${FAILED_CMD:-unknown}"
    echo "Full log    : $BUILD_LOG"
    if [ "$rc" -eq 137 ]; then
      echo "Hint        : exit 137 = process killed (likely out of memory). Try a lower -j."
    fi
    echo

    echo "---------- Matched error lines (with context) ----------"
    grep -nE -B3 -A6 \
      'error:|fatal error|undefined reference|ld(\.lld)?: error|No rule to make target|\*\*\*|Killed|Segmentation fault|Permission denied|command not found' \
      "$BUILD_LOG" | head -n 300
    echo

    echo "---------- Last 80 lines of the build log ----------"
    tail -n 80 "$BUILD_LOG"
    echo
  } > "$ERROR_LOG" 2>&1

  # With -jN the real error is often buried by other parallel jobs.
  # Re-run single-threaded: make resumes from the failed target, so this is
  # quick and the real error lands at the bottom.
  if [ "$STAGE" = "build" ] && [ "${#MAKE_ARGS[@]}" -gt 0 ]; then
    {
      echo "---------- make -j1 re-run (clean error output) ----------"
      make -j1 "${MAKE_ARGS[@]}" 2>&1 | tail -n 80
    } >> "$ERROR_LOG" 2>&1
  fi

  cp -f "$ERROR_LOG" "$LOG_DIR/error-${RUN_ID}.log"

  echo
  echo "!! Build failed (exit $rc, stage: $STAGE)."
  echo "!! Error report : $ERROR_LOG"
  echo "!! Full log     : $BUILD_LOG"
}
trap on_exit EXIT

MAKE_ARGS=()

# If the "out" folder already exists, assume the toolchain and setup have already been configured.
# previously performed -> skip all setup steps and build directly
# (incremental build, out/not deleted so that the build is faster).
if [ "$OUT_EXISTED" -eq 1 ]; then
  SKIP_SETUP=1
  echo "==> 'out' folder detected, skipping setup stage (timezone/deps/toolchain/KernelSU-Next)"
else
  SKIP_SETUP=0
fi

if [ "$SKIP_SETUP" -eq 0 ]; then
  STAGE="setup"

  # ===== ⏰ Prepare timezone =====
  # NOTE: "Asia/Delhi" does not exist in tzdata; the India zone is Asia/Kolkata.
  echo "==> Setting timezone to Asia/Kolkata"
  sudo rm -f /etc/localtime
  sudo ln -s /usr/share/zoneinfo/Asia/Kolkata /etc/localtime

  # ===== 📦 Install Dependencies =====
  echo "==> Installing dependencies"
  sudo apt update -y
  sudo apt install -y bc cpio flex bison aptitude git python-is-python3 tar aria2 perl wget curl lz4 libssl-dev ccache

  # ===== 🔧 Clone Toolchains =====
  echo "==> Cloning toolchains"
  if [ -f "$KERNEL_DIR/clang/bin/clang" ]; then
    echo "Clang toolchain already exists, skipping..."
  else
    mkdir -p clang && cd clang
    curl -LO --connect-timeout 30 --max-time 300 "https://raw.githubusercontent.com/Neutron-Toolchains/antman/main/antman"
    chmod a+x antman
    ./antman -S
    ./antman --patch=glibc
    cd "$KERNEL_DIR"
  fi

  if [ -d "$KERNEL_DIR/gcc64" ]; then
    echo "gcc64 toolchain already exists, skipping..."
  else
    git clone https://github.com/greenforce-project/gcc-arm64 -b main --depth=1 gcc64
  fi

  if [ -d "$KERNEL_DIR/gcc32" ]; then
    echo "gcc32 toolchain already exists, skipping..."
  else
    git clone https://github.com/greenforce-project/gcc-arm -b main --depth=1 gcc32
  fi

else
  echo "==> The setup step is skipped. Ensure that the 'clang/', 'gcc64/', and 'gcc32/' folders are complete from the previous build."
fi

# ===== ⚡ Speed Optimizations =====
export XZ_OPT="-T0"

# ===== ⚙️ Setup Environment =====
echo "==> Setting up environment variables"
export BUILD_TIME="$(TZ=Asia/Kolkata date '+%d%m%Y-%H%M')"
export CLANG_PATH="$KERNEL_DIR/clang"
export GCC64_PATH="$KERNEL_DIR/gcc64"
export GCC32_PATH="$KERNEL_DIR/gcc32"

# ===== 📅 Set BUILD DATE =====
export BUILD_DATE="\"$(TZ=Asia/Kolkata date '+%b %d %Y')\""

# ===== 🤖 KernelSU Selection =====
BUILD_KSU=0
if [ -n "$KSU" ]; then
  if [ "$KSU" = "1" ] || [ "$KSU" = "y" ] || [ "$KSU" = "yes" ]; then
    BUILD_KSU=1
  else
    BUILD_KSU=0
  fi
elif [ -t 0 ]; then
  echo ""
  echo "========================================"
  echo "  Do you want to build with KernelSU?"
  echo "========================================"
  read -r -p "[y/N]: " ksu_choice || true
  case "$ksu_choice" in
    [yY]|[yY][eE][sS])
      BUILD_KSU=1
      ;;
    *)
      BUILD_KSU=0
      ;;
  esac
else
  BUILD_KSU=0
fi

if [ "$BUILD_KSU" -eq 1 ]; then
  echo "==> KernelSU: ENABLED"
  KSU_TAG="-KSU"
else
  echo "==> KernelSU: DISABLED"
  KSU_TAG=""
fi

# ===== 🛠️ Build Kernel =====
echo "==> Building kernel"
export ARCH=arm64
export PATH="$CLANG_PATH/bin:$GCC64_PATH/bin:$GCC32_PATH/bin:$PATH"
export KBUILD_BUILD_USER=NRanjan-17
export KBUILD_BUILD_HOST=MiniBox
export KBUILD_COMPILER_STRING="$CLANG_PATH/clang"
export CFLAGS_EXTRA="-DBUILD_DATE=$BUILD_DATE"

# Fail early with a clear message if out/ is reused but the toolchain is gone
if [ ! -x "$CLANG_PATH/bin/clang" ]; then
  echo "!! $CLANG_PATH/bin/clang not found. Delete 'out' once so the setup stage can fetch the toolchains."
  exit 1
fi

# Use ccache if available for faster rebuilds
if command -v ccache &>/dev/null; then
  echo "==> ccache detected, enabling compiler cache"
  # Hash the compiler by content, not by mtime. With the default
  # (compiler_check=mtime) every toolchain re-sync (antman -S, fresh clone)
  # changes the mtime and throws the whole cache away.
  export CCACHE_COMPILERCHECK=content
  export CCACHE_MAXSIZE="${CCACHE_MAXSIZE:-15G}"
  ccache -z >/dev/null
  CC_CMD="ccache clang"
else
  CC_CMD="clang"
fi

# The defconfig + fragments are applied when out/ is new, and again whenever
# one of the config files is newer than out/.config. This keeps out/ (and its
# objects) when you edit the defconfig/fragments, so there is no need to
# rm -rf out just to pick up a config change. Otherwise only KernelSU is toggled.
STAGE="config"
APPLY_DEFCONFIG=0
if [ ! -f out/.config ]; then
  APPLY_DEFCONFIG=1
elif [ -n "$(find arch/arm64/configs/vendor/msm8953-perf_defconfig \
        arch/arm64/configs/vendor/mi8953.config \
        arch/arm64/configs/vendor/ksu.config \
        -newer out/.config 2>/dev/null)" ]; then
  echo "==> config files changed since the last build, re-applying defconfig (keeping out/)"
  APPLY_DEFCONFIG=1
fi

if [ "$APPLY_DEFCONFIG" -eq 1 ]; then
  if [ "$BUILD_KSU" -eq 1 ]; then
    make O=out ARCH=arm64 CC="$CC_CMD" LLVM=1 LLVM_IAS=1 vendor/msm8953-perf_defconfig vendor/mi8953.config vendor/ksu.config
  else
    make O=out ARCH=arm64 CC="$CC_CMD" LLVM=1 LLVM_IAS=1 vendor/msm8953-perf_defconfig vendor/mi8953.config
  fi
else
  # Incremental build: toggle KernelSU based on user choice
  if [ "$BUILD_KSU" -eq 1 ]; then
    make O=out ARCH=arm64 CC="$CC_CMD" LLVM=1 LLVM_IAS=1 vendor/ksu.config
  else
    ./scripts/config --file out/.config --disable CONFIG_KSU
  fi
fi

# Always settle the config non-interactively, so the real build never stops
# at a "(NEW)" Kconfig prompt.
make O=out ARCH=arm64 CC="$CC_CMD" LLVM=1 LLVM_IAS=1 olddefconfig

# Shared make arguments (also reused by the -j1 re-run in the error handler)
MAKE_ARGS=(
  O=out ARCH=arm64 LLVM=1 LLVM_IAS=1 CC="$CC_CMD"
  CLANG_TRIPLE="$CLANG_PATH/aarch64-linux-gnu-"
  CROSS_COMPILE="$GCC64_PATH/bin/aarch64-elf-"
  CROSS_COMPILE_ARM32="$GCC32_PATH/bin/arm-eabi-"
)

STAGE="build"
make -j"$(nproc --all)" "${MAKE_ARGS[@]}"

if command -v ccache &>/dev/null; then
  echo "==> ccache stats for this build:"
  ccache -s
fi

# ===== Clone AnyKernel3 =====
STAGE="package"
echo "==> Packaging with AnyKernel3"
if [ -d "$KERNEL_DIR/AnyKernel" ]; then
  echo "AnyKernel folder already exists, updating..."
  rm -rf "$KERNEL_DIR/AnyKernel"
fi
git clone https://github.com/mido-nxt/Anykernel3.git AnyKernel
cp out/arch/arm64/boot/Image.gz-dtb AnyKernel/

# ===== Zip kernel =====
cd AnyKernel
ZIP_NAME="HYPERKERNEL${GIT_REF_NAME}${KSU_TAG}-${BUILD_TIME}.zip"
zip -r "../${ZIP_NAME}" *
cd "$KERNEL_DIR"

echo "==> Done. Flashable zip is in $KERNEL_DIR/${ZIP_NAME}"

# ===== ☁️ Upload to Gofile (no login/token) =====
STAGE="upload"
echo "==> Uploading ${ZIP_NAME} to Gofile..."

# Get the best upload server recommended by Gofile
GOFILE_SERVER="$(curl -s --connect-timeout 15 --max-time 60 https://api.gofile.io/servers | grep -o '"name":"[a-zA-Z0-9]*"' | head -n1 | cut -d'"' -f4)"

if [ -z "$GOFILE_SERVER" ]; then
  echo "!! Failed to retrieve Gofile server; upload cancelled."
else
  UPLOAD_RESPONSE="$(curl -s --connect-timeout 15 --max-time 1800 -F "file=@${ZIP_NAME}" "https://${GOFILE_SERVER}.gofile.io/uploadFile")"
  echo "$UPLOAD_RESPONSE"

  DOWNLOAD_PAGE="$(echo "$UPLOAD_RESPONSE" | grep -o '"downloadPage":"[^"]*"' | cut -d'"' -f4 | sed 's/\\\//\//g')"

  if [ -n "$DOWNLOAD_PAGE" ]; then
    echo "==> Upload successful! Download link: $DOWNLOAD_PAGE"
  else
    echo "!! Upload failed or the Gofile response format has changed; check UPLOAD_RESPONSE above."
  fi
fi

echo "==> Full build log: $BUILD_LOG"
