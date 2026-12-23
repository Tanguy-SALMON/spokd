#!/usr/bin/env bash
# Builds bin/spokd (V default mode, no compiler flag).
set -euo pipefail
export V_C_ERROR_BUG_REPORT_DISABLED=1   # never send compiler reports anywhere
cd "$(dirname "$0")/.."
mkdir -p bin
exec v -o "${SPOKD_OUT:-bin/spokd}" src/
