"""Install one fail-closed rc_gate context via embedded BFRT Python.

BF-SDE 9.7.0 on the lab switches ships no external bfrt_grpc/grpcio client that
the on-switch interpreter can import.  This file therefore runs inside:

    bfshell -b /abs/path/bfrt_setup.py

A controlling TTY is required by the embedded interpreter; run_hw_test.sh wraps
the call in script(1).

The native T2NA program names its ingress control RcIngress.

Environment:
  RC_PROGRAM  P4 program name (default rc_gate)
  RC_INGRESS  ingress dev_port for the ucli/CPU test injector (required)
  RC_SRC      IPv4 source, dotted (default 10.0.0.1)
  RC_DST      IPv4 destination (default 10.0.0.2)
  RC_QP       BTH QP (default 1)
  RC_IDX      compact context/register slot (default 7)
  RC_OUT      egress dev_port toward the RNIC/test receiver (required)
"""
import os


def ipv4(text):
    return int("".join("%02x" % int(x) for x in text.split(".")), 16)


PROG = os.environ.get("RC_PROGRAM", "rc_gate")
try:
    INGRESS = int(os.environ["RC_INGRESS"], 0)
except KeyError:
    raise SystemExit("RC_INGRESS is required: set the Tofino2 injector dev_port")
SRC_TEXT = os.environ.get("RC_SRC", "10.0.0.1")
DST_TEXT = os.environ.get("RC_DST", "10.0.0.2")
SRC = ipv4(SRC_TEXT)
DST = ipv4(DST_TEXT)
QP = int(os.environ.get("RC_QP", "1"), 0) & 0xFFFFFF
IDX = int(os.environ.get("RC_IDX", "7"), 0)
try:
    OUT = int(os.environ["RC_OUT"], 0)
except KeyError:
    raise SystemExit("RC_OUT is required: set the Tofino2 egress dev_port")

try:
    bfrt  # noqa: F821: provided by embedded bfrt_python
except NameError:
    raise SystemExit("this script must run inside bfshell -b (embedded BFRT)")

# The context table is replicated across pipes; this SDE accepts the aggregate
# pipe target for table adds.  The ingress_port in the key scopes the match.
bfrt.set_pipe(0xFFFF)
prog = getattr(bfrt, PROG)
pipe_root = getattr(prog, "pipe")
if not hasattr(pipe_root, "RcIngress"):
    raise SystemExit("cannot find pipe.RcIngress BFRT object for %s" % PROG)
ig = pipe_root.RcIngress

try:
    ig.rc_context.delete(ingress_port=INGRESS, src=SRC, dst=DST, qp=QP)
except Exception:
    pass

ig.rc_context.add_with_rc_lookup(
    ingress_port=INGRESS, src=SRC, dst=DST, qp=QP, idx=IDX, out_port=OUT)

print("RC_CONTEXT_INSTALLED prog=%s ingress_control=RcIngress in=%d %s->%s qp=%d idx=%d out=%d"
      % (PROG, INGRESS, SRC_TEXT, DST_TEXT, QP, IDX, OUT))
