#!/usr/bin/env bash
# Build, install, and optionally load rc_gate on an Intel Tofino2 BF-SDE host.
#
# This operational script belongs to the BF-SDE 9.7.0 Tofino2 prototype.  The
# build/install path is non-disruptive; bf_switchd is restarted only with
# the explicit --restart flag.
#
# Usage:
#   SDE_ROOT=/root/onl-bf-sde \
#   PCIE_SYSFS=/sys/devices/.../0000:xx:00.0 PCIE_BUS=xx \
#   ./deploy/load_rc_gate_tofino2.sh
#
#   SDE_ROOT=/root/onl-bf-sde \
#   PCIE_SYSFS=/sys/devices/.../0000:xx:00.0 PCIE_BUS=xx \
#   PORTS="1/0,2/0" PORT_SPEED=100G \
#   ./deploy/load_rc_gate_tofino2.sh --restart
set -euo pipefail

SDE_ROOT=${SDE_ROOT:-/root/onl-bf-sde}
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
PROG=${RC_PROGRAM:-rc_gate}
STAGE=${RC_STAGE:-/tmp/rc_tofino2/stage}
PD_REL=${PD_REL:-share/tofinopd/$PROG}
PD="$SDE_ROOT/install/$PD_REL"
CONF_REL=${CONF_REL:-share/p4/targets/tofino2}
CONF="$SDE_ROOT/install/$CONF_REL/${PROG}.conf"
RESTART=0
PORTS=${PORTS:-}
PORT_SPEED=${PORT_SPEED:-100G}
PCIE_DOMAIN=${PCIE_DOMAIN:-0}
PCIE_BUS=${PCIE_BUS:-}
PCIE_DEV=${PCIE_DEV:-0}
PCIE_FN=${PCIE_FN:-0}
PCIE_SYSFS=${PCIE_SYSFS:-}
CONTEXT_COUNT=${CONTEXT_COUNT:-4096}

while [ $# -gt 0 ]; do
    case "$1" in
        --restart) RESTART=1; shift ;;
        --ports) PORTS="${2:?$0: --ports requires a comma-separated port list}"; shift 2 ;;
        --port-speed) PORT_SPEED="$2"; shift 2 ;;
        --help|-h) grep "^#" "$0" | sed "s/^# \{0,1\}//"; exit 0 ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

if [ -z "$PCIE_SYSFS" ] || [ -z "$PCIE_BUS" ]; then
    echo "Set PCIE_SYSFS and PCIE_BUS for the Tofino2 chassis." >&2
    echo "Example: PCIE_SYSFS=/sys/devices/.../0000:05:00.0 PCIE_BUS=5 $0" >&2
    exit 2
fi

echo "[1/4] native Tofino2/T2NA build"
rm -rf "$STAGE"
CONTEXT_COUNT="$CONTEXT_COUNT" "$ROOT/build_tofino2.sh" "$ROOT/src/$PROG.p4" "$STAGE"
test -f "$STAGE/pipe/tofino2.bin"
test -f "$STAGE/pipe/context.json"
test -f "$STAGE/bf-rt.json"

echo "[2/4] install artifacts under $PD"
mkdir -p "$(dirname "$PD")"
rm -rf "$PD"
mkdir -p "$PD"
cp -a "$STAGE/pipe" "$PD/pipe"
cp -a "$STAGE/bf-rt.json" "$PD/bf-rt.json"
cp -a "$STAGE/p4info.txt" "$PD/p4info.txt" 2>/dev/null || true
cp -a "$STAGE/manifest.json" "$PD/manifest.json" 2>/dev/null || true
cp -a "$STAGE/SHA256SUMS" "$PD/SHA256SUMS" 2>/dev/null || true

mkdir -p "$(dirname "$CONF")"
echo "[3/4] write $CONF"
python3 - "$CONF" "$PROG" "$PD_REL" "$PCIE_SYSFS" "$PCIE_DOMAIN" "$PCIE_BUS" "$PCIE_DEV" "$PCIE_FN" <<PY
import json
import sys
conf, prog, pd_rel, sysfs, domain, bus, dev, fn = sys.argv[1:]
doc = {
    "chip_list": [{
        "id": "asic-0",
        "instance": 0,
        "chip_family": "tofino2",
        "pcie_sysfs_prefix": sysfs,
        "pcie_domain": int(domain),
        "pcie_bus": int(bus, 0),
        "pcie_dev": int(dev, 0),
        "pcie_fn": int(fn, 0),
        "pcie_int_mode": 1,
        "sds_fw_path": "share/tofino_sds_fw/avago/firmware",
    }],
    "instance": 0,
    "p4_devices": [{
        "device-id": 0,
        "agent0": "lib/libpltfm_mgr.so",
        "p4_programs": [{
            "program-name": prog,
            "bfrt-config": "%s/bf-rt.json" % pd_rel,
            "p4_pipelines": [{
                "p4_pipeline_name": "pipe",
                "pipe_scope": [0, 1, 2, 3],
                "context": "%s/pipe/context.json" % pd_rel,
                "config": "%s/pipe/tofino2.bin" % pd_rel,
                "path": "%s" % pd_rel,
            }],
        }],
    }],
}
with open(conf, "w") as f:
    json.dump(doc, f, indent=4)
    f.write("\n")
PY

if [ "$RESTART" -ne 1 ]; then
    echo "[4/4] installed; bf_switchd was not restarted"
    echo "Reload during a maintenance window with: $0 --restart"
    exit 0
fi

if [ ! -e "$PCIE_SYSFS" ]; then
    echo "ERROR: PCIE_SYSFS=$PCIE_SYSFS does not exist on this host" >&2
    exit 2
fi

echo "[4/4] restart bf_switchd with $PROG (disruptive)"
cd "$SDE_ROOT"
# shellcheck disable=SC1091
. ./set_sde.bash >/dev/null 2>&1
pkill -9 bf_switchd 2>/dev/null || true
sleep 2
rmmod bf_knet 2>/dev/null || true
rmmod bf_kdrv 2>/dev/null || true
sleep 1
insmod "$SDE_ROOT/install/lib/modules/bf_kdrv.ko" intr_mode=msi
LOG=/tmp/${PROG}_tofino2_switchd.log
nohup ./run_switchd.sh -p "$PROG" >"$LOG" 2>&1 &

ready=0
for _ in $(seq 1 90); do
    if grep -q "Thrift service for P4 program $PROG" "$LOG" 2>/dev/null; then
        ready=1
        break
    fi
    if grep -q "ERROR.*tofino\|Unsupported.*chip\|failed" "$LOG" 2>/dev/null; then
        echo "bf_switchd reported an error; see $LOG" >&2
        tail -80 "$LOG" >&2 || true
        exit 1
    fi
    sleep 1
done
[ "$ready" -eq 1 ] || { echo "bf_switchd did not become ready; see $LOG" >&2; exit 1; }

if [ -n "$PORTS" ]; then
    CLI=/tmp/${PROG}_tofino2_ports.$$.cli
    {
        echo "ucli"; echo ".."; echo "pm"
        oldIFS=$IFS; IFS=,
        for pt in $PORTS; do
            echo "port-add $pt $PORT_SPEED NONE"
            echo "port-enb $pt"
        done
        IFS=$oldIFS
        echo "sleep 8"
        echo "exit"; echo "exit"; echo "exit"
    } > "$CLI"
    script -q -c "$SDE_ROOT/install/bin/bfshell -f $CLI" /dev/null 2>&1 | tr "\r" "\n" || true
    rm -f "$CLI"
fi

pgrep -af bf_switchd
echo "LOAD_OK program=$PROG config=$CONF"
