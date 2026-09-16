#!/usr/bin/env bash
# Hardware smoke test for the native Tofino2 rc_gate pipeline.
#
# The test resets dataplane state, installs one context, injects the PSN
# sequence through ucli pkt_mgr pkt_tx, reads BFRT counters/register, and
# checks the same oracle as tests/test_gate_verdict.py:
#
#   100(arm) 101(in-order) 101(duplicate) 105(gap) 90(old)
#   -> IN_ORDER=2 DUP=1 OLD=1 GAP=1; final expected PSN=102
#
# CPU/PCIe dev_port, ingress pipe, and front-panel egress dev_port are chassis
# dependent and must be supplied explicitly for the Tofino2 deployment.
#
# Usage:
#   SDE_ROOT=/root/onl-bf-sde \
#   RC_INGRESS=<cpu_dev_port> RC_PIPE=<pipe> RC_OUT=<egress_dev_port> \
#   ./run_hw_test.sh
set -euo pipefail

SDE_ROOT=${SDE_ROOT:-/root/onl-bf-sde}
HERE=$(cd "$(dirname "$0")" && pwd)
BFSHELL=${BFSHELL:-$SDE_ROOT/install/bin/bfshell}
export RC_PROGRAM=${RC_PROGRAM:-rc_gate}
export RC_INGRESS=${RC_INGRESS:?set RC_INGRESS to the Tofino2 ucli CPU/PCIe dev_port}
export RC_PIPE=${RC_PIPE:?set RC_PIPE to the ingress pipe used by the test flow}
export RC_PIPES=${RC_PIPES:-4}
export RC_OUT=${RC_OUT:?set RC_OUT to the Tofino2 egress dev_port}
export RC_SRC=${RC_SRC:-10.0.0.1}
export RC_DST=${RC_DST:-10.0.0.2}
export RC_QP=${RC_QP:-1}
export RC_IDX=${RC_IDX:-7}
PSNS=${RC_PSNS:-"100 101 101 105 90"}

if [ ! -x "$BFSHELL" ]; then
    echo "ERROR: bfshell not executable: $BFSHELL (set SDE_ROOT or BFSHELL)" >&2
    exit 2
fi

bfrt_py() {
    script -q -c "\"$BFSHELL\" -b \"$1\"" /dev/null | tr "\r" "\n"
}

CLI=/tmp/rc_gate_tofino2_pkt_tx.$$.cli
READ_OUT=/tmp/rc_gate_tofino2_read.$$.txt
TX_OUT=/tmp/rc_gate_tofino2_tx.$$.txt
SETUP_OUT=/tmp/rc_gate_tofino2_setup.$$.txt
trap "rm -f \"$CLI\" \"$READ_OUT\" \"$TX_OUT\" \"$SETUP_OUT\"" EXIT

echo "== host-side oracle preflight =="
python3 "$HERE/tests/test_gate_verdict.py"
echo "BFSHELL=$BFSHELL ingress=$RC_INGRESS pipe=$RC_PIPE out=$RC_OUT idx=$RC_IDX"

echo "== reset dataplane state: counters=0, gate slot -> sentinel =="
bfrt_py "$HERE/scripts/bfrt_reset.py" \
    | grep -E "RESET|Error|Traceback|cannot find" || true

echo "== install one fail-closed context entry =="
bfrt_py "$HERE/scripts/bfrt_setup.py" | tee "$SETUP_OUT" \
    | grep -E "RC_CONTEXT_INSTALLED|Error|Traceback|cannot find"
grep -q "RC_CONTEXT_INSTALLED" "$SETUP_OUT"

echo "== inject PSNs: $PSNS =="
RC_PSNS="$PSNS" python3 "$HERE/scripts/pkt_tx_cli.py" > "$CLI"
timeout 60 script -q -c "\"$BFSHELL\" -f \"$CLI\"" /dev/null >"$TX_OUT" 2>&1 || true
TX_FRAMES=$(grep -c "pkt_tx over" "$TX_OUT" || true)
echo "pkt_tx completion markers: $TX_FRAMES / 5"
if [ "$TX_FRAMES" != "5" ]; then
    echo "WARNING: expected five ucli completion markers; inspect $TX_OUT" >&2
fi

echo "== read counters and gate register =="
bfrt_py "$HERE/scripts/bfrt_read.py" | tee "$READ_OUT" | grep -E "COUNTER|GATE_"

echo "== check verdict distribution and final expected PSN =="
python3 - "$READ_OUT" <<PY
import re
import sys

text = open(sys.argv[1]).read()
want = {0: 2, 1: 1, 2: 1, 3: 1}
names = {0: "IN_ORDER", 1: "DUPLICATE", 2: "OLD_REORDER", 3: "FUTURE_GAP"}
got = {}
for idx in want:
    match = re.search(r"COUNTER idx=%d \([A-Z_0-9]+\) pkts=(\d+)" % idx, text)
    got[idx] = int(match.group(1)) if match else -1

match = re.search(
    r"GATE_AUTHORITATIVE control=RcIngress pipe=\d+ idx=\d+ "
    r"armed=True expected_psn=(\d+)", text)
gate = int(match.group(1)) if match else -1
ok = all(got[i] == want[i] for i in want) and gate == 102
print("GOT %s WANT %s GATE_PSN=%s WANT_GATE_PSN=102"
      % ({names[i]: got[i] for i in got},
         {names[i]: want[i] for i in want}, gate))
print("RESULT", "PASS" if ok else "FAIL")
raise SystemExit(0 if ok else 1)
PY
