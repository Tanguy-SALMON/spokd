#!/usr/bin/env bash
# Builds bin/spokd. -cc clang (user decision 2026-12-24): it links the garbage collector into the program, so a spoke needs no
# library of V (the default tcc build loads libgc.dylib from the V folder of the Mac that built it).
set -euo pipefail
export V_C_ERROR_BUG_REPORT_DISABLED=1   # never send compiler reports anywhere
cd "$(dirname "$0")/.."
mkdir -p bin
export MACOSX_DEPLOYMENT_TARGET=11.0   # clang would target this Mac's macOS only; a spoke may run an older one
exec v -cc clang -o "${SPOKD_OUT:-bin/spokd}" src/
