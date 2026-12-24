#!/usr/bin/env bash
# Cross-compiles ambra_core for Android with --remap-path-prefix and C
# -ffile-prefix-map so libambra_core.so embeds no builder home-directory paths.
#
# Usage:
#   scripts/build-core-android.sh [options]
#
# Options:
#   --abis <csv>        Comma-separated Android ABIs (default: arm64-v8a).
#                       Supported: arm64-v8a, armeabi-v7a, x86_64.
#   -o, --output-dir    Output jniLibs directory (default: app/android/app/src/main/jniLibs).
#   --no-verify         Skip running scripts/check-apk-paths.sh on built .so files.
#   --print-env         Print the computed remap flags and exit without compiling.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
REPO_ROOT_LOGICAL="$(cd "$SCRIPT_DIR/.." && pwd -L)"

ABIS="arm64-v8a"
OUTPUT_DIR="$REPO_ROOT/app/android/app/src/main/jniLibs"
VERIFY=1
PRINT_ENV=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --abis)
      ABIS="${2:?--abis requires a value}"
      shift 2
      ;;
    -o|--output-dir)
      OUTPUT_DIR="${2:?--output-dir requires a value}"
      shift 2
      ;;
    --no-verify)
      VERIFY=0
      shift
      ;;
    --print-env)
      PRINT_ENV=1
      shift
      ;;
    -h|--help)
      sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "error: unknown argument: $1" >&2
      exit 2
      ;;
  esac
done

canonical_path() {
  local p="$1"
  if [[ -d "$p" ]]; then
    (cd "$p" && pwd -P)
  else
    printf '%s\n' "$p"
  fi
}

# Build remap pairs from general to specific: rustc (--remap-path-prefix)
# applies the LAST matching prefix, and clang (-ffile-prefix-map) applies the
# longest matching prefix, so general-to-specific works for both.
declare -a REMAP_FROM=()
declare -a REMAP_TO=()

add_remap() {
  local from="$1"
  local to="$2"
  [[ -n "$from" && "$from" != "/" ]] || return 0
  from="${from%/}"
  local i
  for i in "${!REMAP_FROM[@]}"; do
    if [[ "${REMAP_FROM[$i]}" == "$from" ]]; then
      REMAP_TO[$i]="$to"
      return 0
    fi
  done
  REMAP_FROM+=("$from")
  REMAP_TO+=("$to")
}

add_remap_both() {
  local logical="$1"
  local to="$2"
  [[ -n "$logical" ]] || return 0
  add_remap "$logical" "$to"
  local physical
  physical="$(canonical_path "$logical")"
  if [[ "$physical" != "$logical" ]]; then
    add_remap "$physical" "$to"
  fi
}

# 1. General fallback covering any checkout or cache under $HOME.
if [[ -n "${HOME:-}" ]]; then
  add_remap_both "$HOME" "/build-home"
fi

# 2. Toolchain and Cargo caches.
HOME_NORM="${HOME:+${HOME%/}}"
RUSTUP_DIR="${RUSTUP_HOME:-${HOME_NORM:+$HOME_NORM/.rustup}}"
CARGO_DIR="${CARGO_HOME:-${HOME_NORM:+$HOME_NORM/.cargo}}"
if [[ -n "${RUSTUP_DIR:-}" ]]; then
  add_remap_both "$RUSTUP_DIR" "/rustup"
fi
if [[ -n "${CARGO_DIR:-}" ]]; then
  add_remap_both "$CARGO_DIR" "/cargo"
fi

# 3. Sibling seqln checkout (relative path dependency in ambra_core/Cargo.toml).
SEQLN_LOGICAL="$(cd "$REPO_ROOT_LOGICAL/.." && pwd -L)/seqln"
SEQLN_PHYSICAL="$(cd "$REPO_ROOT/.." && pwd -P)/seqln"
if [[ -d "$SEQLN_LOGICAL" ]]; then
  add_remap_both "$SEQLN_LOGICAL" "/seqln"
fi
if [[ -d "$SEQLN_PHYSICAL" ]]; then
  add_remap_both "$SEQLN_PHYSICAL" "/seqln"
fi

# 4. Repository root itself.
add_remap_both "$REPO_ROOT_LOGICAL" "/ambra"
add_remap_both "$REPO_ROOT" "/ambra"

# Assemble CARGO_ENCODED_RUSTFLAGS (unit-separator delimited so spaces in paths
# are preserved safely) and absorb any caller RUSTFLAGS before unsetting it.
# Cargo splits RUSTFLAGS on ASCII whitespace; callers needing spaces inside
# custom flags should pass CARGO_ENCODED_RUSTFLAGS directly.
SEP=$'\x1f'
ENCODED="${CARGO_ENCODED_RUSTFLAGS:-}"
if [[ -n "${RUSTFLAGS:-}" ]]; then
  # Split caller RUSTFLAGS on whitespace into unit-separated entries.
  read -r -a caller_flags <<< "$RUSTFLAGS"
  for flag in "${caller_flags[@]}"; do
    if [[ -n "$ENCODED" ]]; then
      ENCODED+="${SEP}${flag}"
    else
      ENCODED="$flag"
    fi
  done
fi

C_PREFIX_FLAGS=""
for i in "${!REMAP_FROM[@]}"; do
  from="${REMAP_FROM[$i]}"
  to="${REMAP_TO[$i]}"
  remap_flag="--remap-path-prefix=${from}=${to}"
  if [[ -n "$ENCODED" ]]; then
    ENCODED+="${SEP}${remap_flag}"
  else
    ENCODED="$remap_flag"
  fi
  if [[ "$from" != *[[:space:]]* ]]; then
    C_PREFIX_FLAGS+=" -ffile-prefix-map=${from}=${to}"
  fi
done

if [[ "$PRINT_ENV" -eq 1 ]]; then
  printf 'CARGO_ENCODED_RUSTFLAGS='
  printf '%s\n' "${ENCODED//$SEP/ }"
  printf 'CFLAGS_APPEND=%s\n' "${C_PREFIX_FLAGS# }"
  exit 0
fi

unset RUSTFLAGS
export CARGO_ENCODED_RUSTFLAGS="$ENCODED"
export CFLAGS="${CFLAGS:+${CFLAGS} }${C_PREFIX_FLAGS# }"
export CXXFLAGS="${CXXFLAGS:+${CXXFLAGS} }${C_PREFIX_FLAGS# }"

IFS=',' read -r -a ABI_LIST <<< "$ABIS"
declare -a NDK_ARGS=()
for abi in "${ABI_LIST[@]}"; do
  case "$abi" in
    arm64-v8a|armeabi-v7a|x86_64)
      NDK_ARGS+=(-t "$abi")
      ;;
    *)
      echo "error: unsupported Android ABI '$abi' (expected arm64-v8a, armeabi-v7a, or x86_64)" >&2
      exit 2
      ;;
  esac
done

mkdir -p "$OUTPUT_DIR"
(
  cd "$REPO_ROOT/ambra_core"
  cargo ndk ${NDK_ARGS[@]+"${NDK_ARGS[@]}"} -o "$OUTPUT_DIR" build --release
)

if [[ "$VERIFY" -eq 1 ]]; then
  declare -a BUILT_SOS=()
  for abi in "${ABI_LIST[@]}"; do
    BUILT_SOS+=("$OUTPUT_DIR/$abi/libambra_core.so")
  done
  "$SCRIPT_DIR/check-apk-paths.sh" ${BUILT_SOS[@]+"${BUILT_SOS[@]}"}
fi
