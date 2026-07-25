#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Static acceptance gates for a packaged binary, shared by the odio build repos.
#
# These are the checks that can be made from the ELF alone, so they run on the
# runner with cross binutils and need neither the target hardware nor QEMU.
# Runtime checks (does it actually start, does `--version` answer) cannot be
# done here for a foreign arch — they belong inside the per-arch builder, where
# execution is native.
#
# Usage:
#   check-binary.sh --binary <path> --arch <amd64|arm64|armhf|armv7hf>
#                   [--glibc-max 2.36] [--expect-cpu-arch v6]
#
# Every gate exists because something shipped, or nearly shipped, wrong:
#   ELF machine      a build that silently fell back to the host arch
#   Tag_CPU_arch     an armhf build assembled as ARMv7 would SIGILL on a Pi 1 /
#                    Zero — `ring`'s perlasm keys on the assembler's __ARM_ARCH,
#                    so a cross toolchain with an armv7 default produces this
#                    even when the Rust target is armv6
#   glibc floor      a builder on a newer base silently raises the floor and the
#                    package stops installing on Raspberry Pi OS
set -euo pipefail

# binutils translates its field labels ("Class:" becomes "Classe :" under a
# French locale), and this script parses them. Caught on a fr_FR host, where the
# Class gate silently read an empty string. A CI runner defaulting to C would
# have hidden it.
export LC_ALL=C

BINARY="" ARCH="" GLIBC_MAX="2.36" EXPECT_CPU_ARCH=""

die() { echo "error: $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --binary)           BINARY="$2"; shift 2 ;;
    --arch)             ARCH="$2"; shift 2 ;;
    --glibc-max)        GLIBC_MAX="$2"; shift 2 ;;
    --expect-cpu-arch)  EXPECT_CPU_ARCH="$2"; shift 2 ;;
    -h|--help)          sed -n '3,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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

# Prefer the target-prefixed binutils; the unprefixed ones read foreign ELFs
# fine for these purposes, so fall back rather than demanding a cross install.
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
# Only meaningful for 32-bit ARM: the attribute records the highest
# architecture any input object was assembled for, so ONE armv7 object in the
# link (typically hand-written asm) raises the whole binary.
#
# Always REPORTED when present, only ENFORCED when --expect-cpu-arch is given.
# Reporting it unconditionally is how you find out what a pipeline is actually
# producing before you commit to a baseline — which is exactly how myMPD's
# armhf build turned out to be v6 despite running on --platform linux/arm/v7.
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
# The highest versioned GLIBC_* symbol the binary imports IS its floor: the
# oldest glibc it can run against.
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
# Informational, but the reason packaging bugs get caught: cross-check this
# against the package's Depends.
echo "  NEEDED:"
"${OBJDUMP}" -p "${BINARY}" | sed -n 's/^ *NEEDED *//p' | sort | sed 's/^/    /'

if [ "${fail}" -ne 0 ]; then
  echo "=== check-binary: FAILED ==="
  exit 1
fi
echo "=== check-binary: ok ==="
