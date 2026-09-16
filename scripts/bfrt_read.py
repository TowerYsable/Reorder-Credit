"""Read rc_gate verdict counters and one gate register through BFRT Python.

Runs inside bfshell embedded bfrt_python; pass an absolute path and use
run_hw_test.sh, which wraps bfshell in script(1) for the required TTY.

The observed BF-SDE 9.7 behaviour is:
  * counter sync/enumeration uses the aggregate pipe target 0xFFFF;
  * register sync uses 0xFFFF, after which a single index can be read per pipe;
  * unused counter entries may be absent or reported by the SDE, so the parser
    is defensive and the hardware test only requires slots 0..3 and 7.

Environment:
  RC_PROGRAM       program name (default rc_gate)
  RC_IDX           watched context/register index (default 7)
  RC_PIPE          authoritative pipe for the injected flow (default 1)
  RC_PIPES         number of pipes to scan (default 4)
"""
import json
import os
import time

PROG = os.environ.get("RC_PROGRAM", "rc_gate")
IDX = int(os.environ.get("RC_IDX", "7"), 0)
WATCH_PIPE = int(os.environ.get("RC_PIPE", "1"), 0)
PIPES = int(os.environ.get("RC_PIPES", "4"), 0)
SENTINEL = 0x7FFFFFFF

VERDICTS = ["IN_ORDER", "DUPLICATE", "OLD_REORDER", "FUTURE_GAP",
            "UNUSED_4", "UNUSED_5", "UNUSED_6", "CTX_MISS"]

try:
    bfrt  # noqa: F821: provided by embedded bfrt_python
except NameError:
    raise SystemExit("this script must run inside bfshell -b (embedded BFRT)")

pipe_root = getattr(bfrt, PROG).pipe
if not hasattr(pipe_root, "RcIngress"):
    raise SystemExit("cannot find pipe.RcIngress BFRT object for %s" % PROG)
ig = pipe_root.RcIngress
CONTROL = "RcIngress"


def word_of(ent):
    """Return the 32-bit register word, tolerating target-specific raw keys."""
    try:
        if not hasattr(ent, "raw"):
            return None
        data = ent.raw()["data"]
        for field_name in ("%s.psn_gate.f1" % CONTROL,
                           "pipe.psn_gate.f1"):
            if field_name in data:
                value = data[field_name]
                return value[0] if isinstance(value, (list, tuple)) else value
    except Exception:
        return None
    return None


bfrt.set_pipe(0xFFFF)
ig.gate_counters.operation_counter_sync()
time.sleep(0.5)
for ent in ig.gate_counters.get(regex=True, print_ents=False, from_hw=True):
    raw = ent.raw()
    idx = raw["key"]["$COUNTER_INDEX"]
    data = raw["data"]
    print("COUNTER idx=%d (%s) pkts=%d bytes=%d"
          % (idx, VERDICTS[idx] if 0 <= idx < len(VERDICTS) else "?",
             data["$COUNTER_SPEC_PKTS"], data["$COUNTER_SPEC_BYTES"]))

ig.psn_gate.operation_register_sync()
time.sleep(0.8)
armed_pipes = []
for pipe in range(PIPES):
    bfrt.set_pipe(pipe)
    try:
        ent = ig.psn_gate.get(IDX, print_ents=False, from_hw=True)
    except Exception:
        ent = None
    word = word_of(ent)
    if word is None:
        print("GATE_WATCH pipe=%d idx=%d unavailable" % (pipe, IDX))
        continue
    armed = word != SENTINEL
    if armed:
        armed_pipes.append(pipe)
    print("GATE_WATCH pipe=%d idx=%d raw=%s armed=%s expected_psn=%s"
          % (pipe, IDX, word, armed, (word & 0xFFFFFF) if armed else "-"))

bfrt.set_pipe(WATCH_PIPE)
try:
    auth = word_of(ig.psn_gate.get(IDX, print_ents=False, from_hw=True))
except Exception:
    auth = None
if auth is None:
    auth = SENTINEL
print("GATE_AUTHORITATIVE control=%s pipe=%d idx=%d armed=%s expected_psn=%s"
      % (CONTROL, WATCH_PIPE, IDX, auth != SENTINEL,
         (auth & 0xFFFFFF) if auth != SENTINEL else "-"))
print("GATE_ARMED_PIPES " + json.dumps(armed_pipes))
bfrt.set_pipe(0xFFFF)
