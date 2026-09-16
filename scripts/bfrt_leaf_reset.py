"""Reset full-leaf RC state through embedded BFRT Python (rc_leaf.p4).

Runs inside:  bfshell -b /abs/path/bfrt_leaf_reset.py

Register.clear() alone is wrong for the gate because its unarmed sentinel is
0x7FFFFFFF and boundary registers use the same sentinel.  This script clears
counters, then rewrites every per-context word of a watched slot (or of all
slots 0..RC_RESET_RANGE-1) to its reset value, and clears the ledger words.

Environment:
  RC_PROGRAM     program name (default rc_leaf)
  RC_IDX         watched context index (default 7)
  RC_LEDGER      watched ledger index (default 0)
  RC_RANGE       if 1, reset slots 0..RC_RESET_RANGE-1 instead of one slot
  RC_RESET_RANGE default 4096
  RC_LEDGER_COUNT number of ledger words to clear when RC_RANGE=1 (default 64)
  RC_PIPES       number of pipes to scan (default 4; reserved by BFRT helper)
"""
import os

PROG = os.environ.get("RC_PROGRAM", "rc_leaf")
IDX = int(os.environ.get("RC_IDX", "7"), 0)
LEDGER = int(os.environ.get("RC_LEDGER", "0"), 0)
RANGE = int(os.environ.get("RC_RESET_RANGE", "4096"), 0)
ALL = os.environ.get("RC_RANGE", "0") == "1"
PIPES = int(os.environ.get("RC_PIPES", "4"), 0)
UNSET = 0x00FFFFFF

try:
    bfrt  # noqa: F821
except NameError:
    raise SystemExit("this script must run inside bfshell -b (embedded BFRT)")

bfrt.set_pipe(0xFFFF)
ig = getattr(getattr(getattr(bfrt, PROG), "pipe"), "RcIngress")


def indices():
    return range(RANGE) if ALL else [IDX]


# counters
try:
    ig.rc_counters.clear()
except Exception as e:
    print("event counter clear: %s" % e)
try:
    ig.rc_total_counters.clear()
except Exception as e:
    print("total counter clear: %s" % e)
try:
    ig.rc_marker_counters.clear()
except Exception as e:
    print("marker counter clear: %s" % e)
try:
    ig.rc_data_counters.clear()
except Exception as e:
    print("data counter clear: %s" % e)
try:
    ig.rc_src_counters.clear()
except Exception as e:
    print("source counter clear: %s" % e)

# per-context state words
for i in indices():
    try:
        ig.owner_reg.entry(register_index=i).modify(0)
        ig.gk_reg.entry(register_index=i).modify(0)
        ig.boundary_reg.entry(register_index=i).modify(0)
        ig.cursor_reg.entry(register_index=i).modify(UNSET)
        ig.fence_reg.entry(register_index=i).modify(0)
        ig.occ_reg.entry(register_index=i).modify(0)
    except Exception as e:
        print("ctx %d reset: %s" % (i, e))

# grant allocator + ledger(s)
try:
    ig.grant_alloc_reg.entry(register_index=0).modify(0)
except Exception as e:
    print("grant alloc: %s" % e)
ledgers = range(int(os.environ.get("RC_LEDGER_COUNT", "64"), 0)) if ALL else [LEDGER]
for li in ledgers:
    try:
        ig.ledger_reg.entry(register_index=li).modify(0)
    except Exception as e:
        print("ledger %d reset: %s" % (li, e))

print("RC_LEAF_STATE_RESET prog=%s slots=%s ledger=%s"
      % (PROG, ("0..%d" % (RANGE - 1)) if ALL else IDX, LEDGER))
