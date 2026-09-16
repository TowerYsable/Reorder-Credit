"""Read full-leaf RC state through embedded BFRT Python (rc_leaf.p4).

Runs inside:  bfshell -b /abs/path/bfrt_leaf_read.py
Synchronizes then reads the per-context words of one watched slot and the
counters, so run_hw_test_leaf.sh can assert the Gatekeeper/owner/gate/
occupancy/fence state and the verdict/event distribution.

Environment:
  RC_PROGRAM program name (default rc_leaf)
  RC_IDX     watched context index (default 7)
  RC_LEDGER  watched ledger index (default 0)
"""
import os
import time

PROG = os.environ.get("RC_PROGRAM", "rc_leaf")
IDX = int(os.environ.get("RC_IDX", "7"), 0)
LEDGER = int(os.environ.get("RC_LEDGER", "0"), 0)

try:
    bfrt  # noqa: F821
except NameError:
    raise SystemExit("this script must run inside bfshell -b (embedded BFRT)")

bfrt.set_pipe(0xFFFF)
ig = getattr(getattr(getattr(bfrt, PROG), "pipe"), "RcIngress")

# the observed 9.7 behaviour needs a sync before a register read
for obj in (ig.owner_reg, ig.gk_reg, ig.boundary_reg, ig.cursor_reg,
            ig.fence_reg, ig.occ_reg, ig.ledger_reg, ig.grant_alloc_reg):
    try:
        obj.operation_sync()
    except Exception:
        try:
            obj.entry(register_index=IDX)
        except Exception:
            pass
    time.sleep(0.02)


def one(obj, idx):
    try:
        resp = obj.entry(REGISTER_INDEX=idx) if False else obj.get(
            register_index=idx)
        data = resp.data[b'$REGISTER_DATA'] if hasattr(resp, "data") else None
        return data
    except Exception:
        return None


def dump_reg(name, obj, idx):
    try:
        e = obj.entry(register_index=idx).value
        print("REG %s[%d]=%s" % (name, idx, e))
    except Exception as ex:
        # fall back to raw get
        try:
            print("REG %s[%d]=%s" % (name, idx, obj.get(register_index=idx)))
        except Exception:
            print("REG %s[%d]=<unreadable %s>" % (name, idx, ex))


for nm, obj in (("owner", ig.owner_reg), ("gk", ig.gk_reg),
                ("boundary", ig.boundary_reg), ("cursor", ig.cursor_reg),
                ("fence", ig.fence_reg), ("occ", ig.occ_reg)):
    dump_reg(nm, obj, IDX)
dump_reg("ledger", ig.ledger_reg, LEDGER)
dump_reg("grant_alloc", ig.grant_alloc_reg, 0)
print("RC_LEAF_STATE_DUMPED prog=%s ctx=%d ledger=%d" % (PROG, IDX, LEDGER))
