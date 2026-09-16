#!/usr/bin/env bash
# Build the FULL RC leaf dataplane (Gatekeeper + Dual-Ledger Arbiter +
# PSN Gate + TM FIFO accounting + drain-marker fence + RC envelope) for the
# native Intel Tofino2/T2NA target.
#
# Cross-compilation host: a lab BF-SDE 9.7.0 Tofino1 switch/build server
# (hostname/IP anonymized for submission).  Its bf-p4c supports
# --target tofino2 --arch t2na, so a Tofino2 program is cross-compiled on
# the Tofino1 host.
#
# This script runs ON that build host under the BF-SDE environment:
#   SDE_ROOT=/root/onl-bf-sde ./build_tofino2_full.sh
#
# It only invokes bf-p4c and writes a standalone output directory; it does
# not install artifacts and never restarts bf_switchd.
set -euo pipefail

SDE_ROOT=${SDE_ROOT:-/root/onl-bf-sde}
HERE=$(cd "$(dirname "$0")" && pwd)
BF_P4C=${BF_P4C:-$SDE_ROOT/install/bin/bf-p4c}
SRC=${1:-$HERE/src/rc_leaf.p4}
OUT=${2:-$HERE/build/tofino2_full}
CONTEXT_COUNT=${CONTEXT_COUNT:-4096}
LEDGER_COUNT=${LEDGER_COUNT:-64}
POOL_COUNT=${POOL_COUNT:-64}

rm -rf "$OUT"
mkdir -p "$OUT"
{
    echo "date_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    echo "hostname=$(hostname)"
    echo "kernel=$(uname -a)"
    echo "platform=$(cat /etc/onl/platform 2>/dev/null || true)"
    echo "sde_root=$SDE_ROOT"
    echo "bf_p4c=$BF_P4C"
    echo "src=$SRC"
    echo "src_sha256=$(sha256sum "$SRC" | awk '{print $1}')"
    echo "context_count=$CONTEXT_COUNT ledger_count=$LEDGER_COUNT pool_count=$POOL_COUNT"
    "$BF_P4C" --version || true
    if [ -f "$SDE_ROOT/bf-sde-9.7.0.manifest" ]; then
        echo '--- SDE manifest ---'
        cat "$SDE_ROOT/bf-sde-9.7.0.manifest"
    fi
} > "$OUT/environment.log" 2>&1

set +e
"$BF_P4C" \
    --target tofino2 \
    --arch t2na \
    --std p4-16 \
    -g --create-graphs --verbose 2 \
    -DCONTEXT_COUNT="$CONTEXT_COUNT" \
    -DLEDGER_COUNT="$LEDGER_COUNT" \
    -DPOOL_COUNT="$POOL_COUNT" \
    -DPOOL_FIFOS="$POOL_COUNT" \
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
    grep -E "error|Error" "$OUT/stderr.log" | head -40 >&2 || true
    exit "$rc"
fi

if [ -f "$OUT/pipe/tofino2.bin" ]; then
    echo "binary=$(ls -l "$OUT/pipe/tofino2.bin" | awk '{print $5, $9}')"
fi
grep -E "warning" "$OUT/stderr.log" | head -20 || true
(
    cd "$OUT"
    find . -type f ! -name SHA256SUMS -print0 2>/dev/null | sort -z | xargs -0 sha256sum > SHA256SUMS
)
echo "FULL-LEAF BUILD_OK out=$OUT"
