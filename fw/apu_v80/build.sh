#!/usr/bin/env bash
# Build the A72 first-light ELF.
#
# MUST run inside versal-shell: the Xilinx gcc wrappers are #!/bin/bash scripts
# and NixOS has no /bin/bash.
#
#   versal-shell -c 'bash fw/apu_v80/build.sh'
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Usage: build.sh [output_elf_path]   (default: fw/apu_v80/build/apu_first_light.elf)
# Env:   CC -- an AArch64 cross gcc. A host gcc leaked from a stdenv (CC=gcc/cc) is
#              ignored in favour of the Vitis default, as in build_r5_provider.sh.
case "${CC:-}" in
    *aarch64*-gcc) ;;
    *) CC=/share/xilinx/2025.1/gnu/aarch64/lin/aarch64-none/bin/aarch64-none-elf-gcc ;;
esac
OUT_ELF="${1:-$HERE/build/apu_first_light.elf}"
mkdir -p "$(dirname "$OUT_ELF")"
# -Wl,-z,max-page-size=4096 is REQUIRED: the default 64 KB alignment back-aligns
# the LOAD segment to 0xFFFC0000, below the intended 0xFFFC1000 base.
"$CC" -march=armv8-a -O2 -ffreestanding -nostdlib -nostartfiles \
      -Wall -Wextra \
      -Wl,-z,max-page-size=4096 \
      -Wl,-T,"$HERE/src/lscript.ld" \
      -o "$OUT_ELF" \
      "$HERE/src/start.S" "$HERE/src/first_light.c"
echo "built $OUT_ELF"
