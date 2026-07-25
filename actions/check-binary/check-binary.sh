#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Static acceptance gates for a packaged binary, shared by the odio build repos.
# ELF-only checks, so they need neither the target hardware nor QEMU; runtime
# checks belong in the per-arch builder, where execution is native.
#
# Usage:
#   check-binary.sh --binary <path> --arch <amd64|arm64|armhf|armv7hf>
#                   [--glibc-max 2.36] [--expect-cpu-arch v6]
#
set -euo pipefail

# binutils translates its field labels ("Classe :" under fr_FR) and this script
# parses them.
export LC_ALL=C

BINARY="" ARCH="" GLIBC_MAX="2.36" EXPECT_CPU_ARCH=""

die() { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --binary)           BINARY="$2"; shift 2 ;;
    --arch)             ARCH="$2"; shift 2 ;;
    --glibc-max)        GLIBC_MAX="$2"; shift 2 ;;
    --expect-cpu-arch)  EXPECT_CPU_ARCH="$2"; shift 2 ;;
    -h|--help)          sed -n '4,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "${BINARY}" ] || die "--binary is required"
[ -n "${ARCH}" ]   || die "--arch is required"
[ -f "${BINARY}" ] || die "no such file: ${BINARY}"

case "${ARCH}" in
  amd64)   TRIPLET="x86_64-linux-gnu";   ELF_MACHINE="X86-64" ;;
  arm64)   TRIPLET="aarch64-linux-gnu";  ELF_MACHINE="AArch64" ;;
  armhf)   TRIPLET="arm-linux-gnueabihf"; ELF_MACHINE="ARM" ;;
  armv7hf) TRIPLET="arm-linux-gnueabihf"; ELF_MACHINE="ARM" ;;
  *) die "unsupported arch: ${ARCH} (expected amd64, arm64, armhf or armv7hf)" ;;
esac

# Unprefixed binutils read foreign ELFs fine here, so fall back rather than
# demanding a cross install.
pick() {
  if command -v "${TRIPLET}-$1" >/dev/null 2>&1; then echo "${TRIPLET}-$1"
  elif command -v "$1" >/dev/null 2>&1; then echo "$1"
  else die "neither ${TRIPLET}-$1 nor $1 found in PATH"; fi
}
READELF="$(pick readelf)"
OBJDUMP="$(pick objdump)"

fail=0
note() { echo "  $*"; }
bad()  { echo "::error::$*"; fail=1; }

echo "=== check-binary: ${BINARY} (${ARCH}) ==="

# ---------- ELF machine ----------
machine="$("${READELF}" -h "${BINARY}" | sed -n 's/^ *Machine: *//p')"
class="$("${READELF}" -h "${BINARY}" | sed -n 's/^ *Class: *//p')"
note "Class: ${class}   Machine: ${machine}"
case "${machine}" in
  *"${ELF_MACHINE}"*) ;;
  *) bad "ELF machine is '${machine}', expected to contain '${ELF_MACHINE}' for ${ARCH}" ;;
esac

# ---------- ARM CPU baseline ----------
# The attribute is the highest architecture of ANY input object, so one armv7
# asm file raises the whole binary. Always reported, enforced only on request.
cpu="$("${READELF}" -A "${BINARY}" 2>/dev/null | sed -n 's/^ *Tag_CPU_arch: *//p' | head -1 || true)"
[ -n "${cpu}" ] && note "Tag_CPU_arch: ${cpu}"

if [ -n "${EXPECT_CPU_ARCH}" ]; then
  if [ -z "${cpu}" ]; then
    bad "no Tag_CPU_arch attribute — cannot prove the ${EXPECT_CPU_ARCH} baseline"
  else
    # v6 is satisfied by the v6 variants; anything higher is a real regression.
    case "${EXPECT_CPU_ARCH}:${cpu}" in
      v6:v6|v6:v6KZ|v6:v6K|v6:v6T2) ;;
      v7:v7|v7:v7E-M) ;;
      *) [ "${EXPECT_CPU_ARCH}" = "${cpu}" ] \
           || bad "Tag_CPU_arch is ${cpu}, expected ${EXPECT_CPU_ARCH} — this binary would SIGILL on the oldest supported CPU" ;;
    esac
  fi
fi

# ---------- glibc floor ----------
# The highest GLIBC_* symbol imported is the oldest glibc it can run against.
floor="$("${OBJDUMP}" -T "${BINARY}" 2>/dev/null \
         | grep -oE 'GLIBC_[0-9]+\.[0-9]+' | sort -Vu | tail -1 || true)"
note "glibc floor: ${floor:-none}"
if [ -n "${floor}" ]; then
  # sort -V puts the higher version last; if that is not our ceiling, the
  # binary needs something newer than allowed.
  highest="$(printf '%s\nGLIBC_%s\n' "${floor}" "${GLIBC_MAX}" | sort -V | tail -1)"
  [ "${highest}" = "GLIBC_${GLIBC_MAX}" ] \
    || bad "glibc floor ${floor} exceeds the allowed GLIBC_${GLIBC_MAX}"
fi

# ---------- required shared libraries ----------
# Informational; cross-check against the package's Depends.
echo "  NEEDED:"
"${OBJDUMP}" -p "${BINARY}" | sed -n 's/^ *NEEDED *//p' | sort | sed 's/^/    /'

if [ "${fail}" -ne 0 ]; then
  echo "=== check-binary: FAILED ==="
  exit 1
fi
echo "=== check-binary: ok ==="
