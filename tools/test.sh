#!/usr/bin/env bash
# Tests: every src/*_test.v, or the files given (tools/test.sh src/jobs_test.v).
set -euo pipefail
export V_C_ERROR_BUG_REPORT_DISABLED=1
export VFLAGS="-cc clang"   # as tools/build.sh: tests check what is shipped
cd "$(dirname "$0")/.."
if [ $# -gt 0 ]; then exec v test "$@"; else exec v test src/; fi
