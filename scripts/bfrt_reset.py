"""Reset rc_gate counters and the watched gate register through BFRT Python.

Run inside bfshell embedded bfrt_python (absolute path; run_hw_test.sh supplies
a TTY through script(1)):

    bfshell -b /abs/path/bfrt_reset.py

Register.clear() writes zero, but the gate uses 0x7FFFFFFF as its unarmed
sentinel (zero would mean armed and expecting PSN 0).  Rewrite the watched slot
and verify it on each ingress pipe before a test.

Environment:
  RC_PROGRAM  program name (default rc_gate)
  RC_IDX      context/register slot (default 7)
  RC_PIPES    pipe count to probe (default 4)
"""
import os
import time

PROG = os.environ.get("RC_PROGRAM", "rc_gate")
IDX = int(os.environ.get("RC_IDX", "7"), 0)
PIPES = int(os.environ.get("RC_PIPES", "4"), 0)
SENTINEL = 0x7FFFFFFF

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
    """Extract a 32-bit gate word across T2NA/TNA raw BFRT field naming."""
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
try:
    ig.gate_counters.clear()
    print("RESET counters cleared")
except Exception as exc:
    print("RESET counter clear note: %r" % exc)

for pipe in range(PIPES):
    # Start with an aggregate write; this SDE replicates ordinary register
    # mods across pipes.  Then read the target pipe and repair it if needed.
    bfrt.set_pipe(0xFFFF)
    ig.psn_gate.mod(REGISTER_INDEX=IDX, f1=SENTINEL)
    time.sleep(0.05)
    bfrt.set_pipe(pipe)
    word = word_of(ig.psn_gate.get(IDX, print_ents=False, from_hw=True))
    if word is None:
        try:
            ig.psn_gate.mod(REGISTER_INDEX=IDX, f1=SENTINEL)
            time.sleep(0.05)
            word = word_of(ig.psn_gate.get(IDX, print_ents=False, from_hw=True))
        except Exception:
            word = None
    if word is None:
        print("RESET pipe=%d slot=%d unavailable" % (pipe, IDX))
    else:
        print("RESET pipe=%d slot=%d word=%s %s"
              % (pipe, IDX, word, "ok" if word == SENTINEL else "STILL_ARMED"))

bfrt.set_pipe(0xFFFF)
print("RESET_DONE control=%s idx=%d sentinel=%d" % (CONTROL, IDX, SENTINEL))
