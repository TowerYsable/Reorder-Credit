#!/usr/bin/env bash
# Partial full-leaf hardware bring-up emitter for native T2NA rc_leaf.p4.
#
# This is intentionally NOT a complete request -> claim -> data -> fence ->
# CLEAR smoke test.  It programs one destination context, emits exactly one
# REQUEST carrier through the chassis-specific CPU/uCLI path, and dumps the
# BFRT state for manual or wrapper-based comparison.  A complete live test
# must additionally drive GRANT/CLAIM/ACK, tagged data in PSN order, both
# drain-marker passes, and CLEAR, while asserting every register/counter.
#
# Usage:
#   SDE_ROOT=/root/onl-bf-sde \
#   RC_INGRESS=<cpu_dev_port> RC_RECIRC=<recirc_dev_port> RC_RNIC=<rnic_dev_port> \
#   ./run_hw_test_leaf.sh
set -euo pipefail

SDE_ROOT=${SDE_ROOT:-/root/onl-bf-sde}
HERE=$(cd "$(dirname "$0")" && pwd)
BFSHELL=${BFSHELL:-$SDE_ROOT/install/bin/bfshell}
export RC_PROGRAM=${RC_PROGRAM:-rc_leaf}
export RC_INGRESS=${RC_INGRESS:?set RC_INGRESS to the CPU/PCIe injector dev_port}
export RC_RECIRC=${RC_RECIRC:?set RC_RECIRC to the drain-marker recirc dev_port}
export RC_RNIC=${RC_RNIC:?set RC_RNIC to the RNIC-facing egress dev_port}
export RC_PIPE=${RC_PIPE:-0}
export RC_PIPES=${RC_PIPES:-4}
export RC_OLD=${RC_OLD:-$RC_RNIC}
export RC_NEW=${RC_NEW:-$RC_RNIC}
export RC_PEER=${RC_PEER:-$RC_INGRESS}
export RC_HOLD=${RC_HOLD:-$RC_INGRESS}
export RC_FIFO=${RC_FIFO:-$RC_RECIRC}
export RC_CPU=${RC_CPU:-$RC_INGRESS}
export RC_IDX=${RC_IDX:-7}
export RC_LEDGER=${RC_LEDGER:-0}
export RC_U=${RC_U:-100}
export RC_B=${RC_B:-107}
export RC_GRANT=${RC_GRANT:-1}
export RC_QTOK=${RC_QTOK:-1}
export RC_HCRED=${RC_HCRED:-10}
export RC_OLD_PATH=${RC_OLD_PATH:-1}
export RC_NEW_PATH=${RC_NEW_PATH:-2}
export RC_COST=${RC_COST:-7}

[ -x "$BFSHELL" ] || { echo "ERROR: bfshell not executable: $BFSHELL" >&2; exit 2; }

bfrt_py() { script -q -c "\"$BFSHELL\" -b \"$1\"" /dev/null | tr '\r' '\n'; }

echo "== reset full-leaf state =="
RC_RANGE=1 RC_RESET_RANGE=64 bfrt_py "$HERE/scripts/bfrt_leaf_reset.py" \
    | grep -E "RC_LEAF_STATE_RESET|error" || true

echo "== install destination role/context/paths (u=$RC_U,b=$RC_B) =="
RC_ROLE=2 bfrt_py "$HERE/scripts/bfrt_leaf_setup.py" \
    | grep -E "RC_LEAF_CONTEXT_INSTALLED"

echo "== emit one REQUEST control carrier (partial bring-up only) =="
# The exact uCLI injector and TM loopback are chassis dependent.  Do not mask
# repeated runs: the first install should be GRANTED; a replay is expected if
# this script is rerun without reset and the same grant/key is observed.
RC_FAMILY=control RC_SUBTYPE=1 \
  RC_QTOK="$RC_QTOK" RC_HCRED="$RC_HCRED" \
  python3 "$HERE/scripts/pkt_leaf_tx_cli.py" \
  | "$BFSHELL" >/tmp/rc_leaf_request.ucli.out 2>&1 || true

echo "== read post-request state =="
bfrt_py "$HERE/scripts/bfrt_leaf_read.py" | tee /tmp/rc_leaf_read.out

echo
echo "NOTE: only reset/context-install/one-REQUEST/read were emitted."
echo "CLAIM, ordered RC_DATA, drain markers and CLEAR are not asserted here."
echo "PARTIAL_LEAF_HW_REQUEST_EMITTED"
