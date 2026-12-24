#!/usr/bin/env bash
# Builds a release Ambra APK from a fixed canonical directory outside /home/ and
# /Users/ so neither libapp.so nor libambra_core.so embeds builder home paths,
# then verifies every native library in the output.
#
# Flutter compiles .dart_tool/flutter_build/dart_plugin_registrant.dart using
# its absolute file:// URI and embeds that string in libapp.so's snapshot data
# (where the engine reads flutter.dart_plugin_registrant at startup). Building
# from a fixed non-home directory eliminates home-directory leaks and keeps
# libapp.so consistent across machines while preserving readable Dart stack traces.
#
# Usage:
#   scripts/build-release-apk.sh [options] [-- <extra flutter build args>]
#
# Options:
#   --abis <csv>        Comma-separated Android ABIs (default: arm64-v8a).
#                       Supported: arm64-v8a, armeabi-v7a, x86_64.
#   --build-dir <dir>   Fixed canonical staging directory outside /home/ and /Users/
#                       (default: $AMBRA_BUILD_DIR or /tmp/ambra-release-build).
#   -o, --output <apk>  Destination APK path
#                       (default: app/build/app/outputs/flutter-apk/app-release.apk).
#   --skip-rust         Reuse existing app/android/app/src/main/jniLibs instead of
#                       running scripts/build-core-android.sh.
#   --aot-only          Assemble only the release Dart AOT snapshot (libapp.so) in
#                       the canonical staging directory and verify its paths (no
#                       Rust core or Android SDK/Gradle required).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

ABIS="arm64-v8a"
BUILD_DIR="${AMBRA_BUILD_DIR:-/tmp/ambra-release-build}"
OUTPUT_APK="$REPO_ROOT/app/build/app/outputs/flutter-apk/app-release.apk"
SKIP_RUST=0
AOT_ONLY=0
declare -a EXTRA_FLUTTER_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --abis)
      ABIS="${2:?--abis requires a value}"
      shift 2
      ;;
    --build-dir)
      BUILD_DIR="${2:?--build-dir requires a value}"
      shift 2
      ;;
    -o|--output)
      OUTPUT_APK="${2:?--output requires a value}"
      shift 2
      ;;
    --skip-rust)
      SKIP_RUST=1
      shift
      ;;
    --aot-only)
      AOT_ONLY=1
      shift
      ;;
    -h|--help)
      sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    --)
      shift
      EXTRA_FLUTTER_ARGS+=("$@")
      break
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

validate_canonical_dir() {
  local dir="$1"
  if [[ "$dir" != /* || "$dir" == "/" ]]; then
    echo "error: --build-dir must be a non-root absolute path: $dir" >&2
    exit 2
  fi
  local check_path="$dir"
  local parent
  parent="$(dirname "$dir")"
  if [[ -d "$parent" ]]; then
    local real_parent
    real_parent="$(cd "$parent" && pwd -P)"
    check_path="${real_parent%/}/$(basename "$dir")"
  fi
  for candidate in "$dir" "$check_path"; do
    case "$candidate" in
      /home|/home/*|/Users|/Users/*)
        echo "error: --build-dir must be outside /home/ and /Users/: $candidate" >&2
        exit 2
        ;;
    esac
    if [[ -n "${HOME:-}" && "$HOME" != "/" ]]; then
      local norm_home="${HOME%/}"
      if [[ "$candidate" == "$norm_home" || "$candidate" == "$norm_home/"* ]]; then
        echo "error: --build-dir must be outside \$HOME ($norm_home): $candidate" >&2
        exit 2
      fi
    fi
  done
}

validate_canonical_dir "$BUILD_DIR"

# Refuse symlinks and foreign-owned directories in shared locations like /tmp.
if [[ -L "$BUILD_DIR" ]]; then
  echo "error: refusing to use symlinked build directory: $BUILD_DIR" >&2
  exit 1
fi
if [[ -e "$BUILD_DIR" ]]; then
  if [[ ! -d "$BUILD_DIR" || ! -O "$BUILD_DIR" ]]; then
    echo "error: build directory exists and is not a directory owned by the current user: $BUILD_DIR" >&2
    exit 1
  fi
  chmod 0700 "$BUILD_DIR"
else
  mkdir -m 0700 "$BUILD_DIR"
fi

# Resolve physical path after creation (e.g., /tmp -> /private/tmp on macOS)
# and re-validate.
BUILD_DIR="$(cd "$BUILD_DIR" && pwd -P)"
validate_canonical_dir "$BUILD_DIR"

# Serialize concurrent invocations targeting the same fixed build directory.
LOCKDIR=""
if command -v flock >/dev/null 2>&1; then
  exec 9>"$BUILD_DIR/.lock"
  flock 9
else
  LOCKDIR="$BUILD_DIR/.lockdir"
  if ! mkdir "$LOCKDIR" 2>/dev/null; then
    echo "error: another build appears to be using $BUILD_DIR ($LOCKDIR exists)" >&2
    exit 1
  fi
fi

STAGED_APP="$BUILD_DIR/app"
AOT_OUT="$BUILD_DIR/aot-out"

cleanup() {
  rm -rf "$STAGED_APP" "$AOT_OUT"
  if [[ -n "$LOCKDIR" ]]; then
    rmdir "$LOCKDIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

IFS=',' read -r -a ABI_LIST <<< "$ABIS"
declare -a FLUTTER_PLATFORMS=()
for abi in "${ABI_LIST[@]}"; do
  case "$abi" in
    arm64-v8a)   FLUTTER_PLATFORMS+=("android-arm64") ;;
    armeabi-v7a) FLUTTER_PLATFORMS+=("android-arm") ;;
    x86_64)      FLUTTER_PLATFORMS+=("android-x64") ;;
    *)
      echo "error: unsupported Android ABI '$abi' (expected arm64-v8a, armeabi-v7a, or x86_64)" >&2
      exit 2
      ;;
  esac
done
FLUTTER_PLATFORM_CSV="$(IFS=','; echo "${FLUTTER_PLATFORMS[*]}")"

rm -rf "$STAGED_APP" "$AOT_OUT"
mkdir -p "$STAGED_APP"

# Stage app/ cleanly without build caches, .dart_tool, jniLibs, or signing secrets.
tar -C "$REPO_ROOT/app" \
  --exclude='./build' \
  --exclude='./.dart_tool' \
  --exclude='./android/.gradle' \
  --exclude='./android/build' \
  --exclude='./android/app/build' \
  --exclude='./android/app/src/main/jniLibs' \
  --exclude='./android/key.properties' \
  -cf - . | tar -C "$STAGED_APP" -xf -

if [[ "$AOT_ONLY" -eq 1 ]]; then
  mkdir -p "$AOT_OUT"
  (
    cd "$STAGED_APP"
    flutter pub get
    for plat in "${FLUTTER_PLATFORMS[@]}"; do
      flutter assemble \
        --no-version-check \
        --output="$AOT_OUT" \
        -dTargetFile=lib/main.dart \
        -dTargetPlatform=android \
        -dBuildMode=release \
        -dAndroidArchs="$plat" \
        -dMinSdkVersion=24 \
        "android_aot_bundle_release_${plat}"
    done
  )
  declare -a AOT_SOS=()
  for abi in "${ABI_LIST[@]}"; do
    AOT_SOS+=("$AOT_OUT/$abi/app.so")
  done
  "$SCRIPT_DIR/check-apk-paths.sh" "${AOT_SOS[@]}"
  exit 0
fi

# Copy release signing config with tight permissions if present; removed on EXIT.
if [[ -f "$REPO_ROOT/app/android/key.properties" ]]; then
  install -m 0600 "$REPO_ROOT/app/android/key.properties" "$STAGED_APP/android/key.properties"
fi

if [[ "$SKIP_RUST" -eq 1 ]]; then
  SRC_JNI="$REPO_ROOT/app/android/app/src/main/jniLibs"
  if [[ ! -d "$SRC_JNI" ]]; then
    echo "error: --skip-rust passed but $SRC_JNI does not exist" >&2
    exit 1
  fi
  mkdir -p "$STAGED_APP/android/app/src/main/jniLibs"
  for abi in "${ABI_LIST[@]}"; do
    if [[ ! -d "$SRC_JNI/$abi" ]]; then
      echo "error: --skip-rust passed but ABI directory missing: $SRC_JNI/$abi" >&2
      exit 1
    fi
    cp -a "$SRC_JNI/$abi" "$STAGED_APP/android/app/src/main/jniLibs/$abi"
  done
else
  "$SCRIPT_DIR/build-core-android.sh" \
    --abis "$ABIS" \
    -o "$STAGED_APP/android/app/src/main/jniLibs"
fi

(
  cd "$STAGED_APP"
  flutter pub get
  flutter build apk --release --target-platform="$FLUTTER_PLATFORM_CSV" \
    ${EXTRA_FLUTTER_ARGS[@]+"${EXTRA_FLUTTER_ARGS[@]}"}
)

BUILT_APK="$STAGED_APP/build/app/outputs/flutter-apk/app-release.apk"
if [[ ! -f "$BUILT_APK" ]]; then
  echo "error: expected release APK not found at $BUILT_APK" >&2
  exit 1
fi

mkdir -p "$(dirname "$OUTPUT_APK")"
cp "$BUILT_APK" "$OUTPUT_APK"

"$SCRIPT_DIR/check-apk-paths.sh" "$OUTPUT_APK"
echo "Release APK verified clean: $OUTPUT_APK"
