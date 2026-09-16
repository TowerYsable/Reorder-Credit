#!/usr/bin/env bash
# Build the native RC PSN-gate dataplane for Intel Tofino2/T2NA.
#
# Run under the BF-SDE 9.7.0 environment used by the Tofino2 prototype.  This
# script invokes bf-p4c and writes a standalone output directory; it does not
# install artifacts or restart bf_switchd.  Use deploy/load_rc_gate_tofino2.sh
# for installation and runtime loading.
#
# Usage:
#   SDE_ROOT=/root/onl-bf-sde ./build_tofino2.sh [SRC_P4] [OUT_DIR]
set -euo pipefail

SDE_ROOT=${SDE_ROOT:-/root/onl-bf-sde}
HERE=$(cd "$(dirname "$0")" && pwd)
BF_P4C=${BF_P4C:-$SDE_ROOT/install/bin/bf-p4c}
SRC=${1:-$HERE/src/rc_gate.p4}
OUT=${2:-$HERE/build/tofino2}
CONTEXT_COUNT=${CONTEXT_COUNT:-4096}

rm -rf "$OUT"
mkdir -p "$OUT"

{
    echo "date_utc=$(date -u "+%Y-%m-%dT%H:%M:%SZ")"
    echo "hostname=$(hostname)"
    echo "kernel=$(uname -a)"
    echo "platform=$(cat /etc/onl/platform 2>/dev/null || true)"
    echo "sde_root=$SDE_ROOT"
    echo "bf_p4c=$BF_P4C"
    echo "src=$SRC"
    echo "src_sha256=$(sha256sum "$SRC" | awk "{print \$1}")"
    echo "context_count=$CONTEXT_COUNT"
    "$BF_P4C" --version || true
    if [ -f "$SDE_ROOT/bf-sde-9.7.0.manifest" ]; then
        echo "--- SDE manifest ---"
        cat "$SDE_ROOT/bf-sde-9.7.0.manifest"
    fi
} > "$OUT/environment.log" 2>&1

set +e
"$BF_P4C" \
    --target tofino2 \
    --arch t2na \
    --std p4-16 \
    --verbose 2 \
    --create-graphs \
    --log-hashes \
    -DCONTEXT_COUNT="$CONTEXT_COUNT" \
    --bf-rt-schema "$OUT/bf-rt.json" \
    --p4runtime-files "$OUT/p4info.txt" \
    --p4runtime-format text \
    -o "$OUT" \
    "$SRC" > "$OUT/stdout.log" 2> "$OUT/stderr.log"
rc=$?
set -e
echo "$rc" > "$OUT/compiler.exitcode"

if [ "$rc" -ne 0 ]; then
    echo "bf-p4c FAILED (exit $rc); tail of stderr:" >&2
    tail -60 "$OUT/stderr.log" >&2 || true
    exit "$rc"
fi

if [ -f "$HERE/scripts/summarize_resources.py" ]; then
    python3 "$HERE/scripts/summarize_resources.py" "$OUT" "$SRC" > "$OUT/resource_summary.txt" || true
fi
( cd "$OUT" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS )

echo "TOFINO2_BUILD_OK out=$OUT"
if [ -f "$OUT/pipe/tofino2.bin" ]; then
    echo "binary=$(ls -l "$OUT/pipe/tofino2.bin" | awk "{print \$5, \$9}")"
fi
echo "---- compiler diagnostics (warning/error lines) ----"
grep -E "warning|error" "$OUT/stderr.log" | head -20 || true
[ -f "$OUT/resource_summary.txt" ] && sed -n "1,20p" "$OUT/resource_summary.txt"
