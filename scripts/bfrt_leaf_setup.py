"""Install one full-leaf RC context via embedded BFRT Python (rc_leaf.p4).

Runs inside:  bfshell -b /abs/path/bfrt_leaf_setup.py
The embedded interpreter needs a controlling TTY; run_hw_test_leaf.sh wraps
the call in script(1).  It programs the core CP tables:

  t_role    per ingress port: SOURCE/DST role, local switch id, CPU port and
            recirculation port;
  t_context_ctrl/t_context_data full-key (ingress_port, IP src,
            IP dst, QP) -> compact context
            index, ledger index, queue-token/holding-credit bundle (fail
            closed: a miss never reaches the state machines);
  t_paths   per context: old/new path egress ports, RNIC port, peer-leaf
            port, source hold port and PSN-indexed FIFO port, plus the
            committed old/new path-id/cost expected from control claims.
  t_src_delta/t_src_left per-context source Gatekeeper boundary arithmetic
            barriers, programmed with committed boundary u,b.

Environment (all optional except RC_INGRESS):
  RC_PROGRAM   program name (default rc_leaf)
  RC_ROLE      1=source leaf, 2=destination leaf (default 2)
  RC_SWITCH_ID local switch id (default 1)
  RC_INGRESS   host-facing ingress dev_port (required)
  RC_CPU       CPU/PCIe injector dev_port (default RC_INGRESS)
  RC_RECIRC    recirculation dev_port for drain markers (required at dst)
  RC_SRC/RC_DST dotted IPv4 (defaults 10.0.0.1 / 10.0.0.2)
  RC_QP        BTH QP (default 1)
  RC_IDX       compact context index (default 7)
  RC_LEDGER    ledger index = egress_port*classes + class (default 0)
  RC_QCFG      queue tokens in the bundle (default 1)
  RC_HCFG      holding credits in the bundle (default 10)
  RC_OLD/RC_NEW/RC_RNIC/RC_PEER/RC_HOLD/RC_FIFO  dev_ports
  RC_OLD_PATH/RC_NEW_PATH  committed path IDs in CLAIM (defaults 1/2)
  RC_COST      committed path cost in CLAIM (default 7)
  RC_U/RC_B    committed boundary PSNs (defaults 100/107)
"""
import os


def ipv4(text):
    return int("".join("%02x" % int(x) for x in text.split(".")), 16)


def envint(name, default=None, required=False):
    val = os.environ.get(name)
    if val is None:
        if required:
            raise SystemExit("%s is required" % name)
        return default
    return int(val, 0)


PROG = os.environ.get("RC_PROGRAM", "rc_leaf")
ROLE = envint("RC_ROLE", 2)
SWITCH_ID = envint("RC_SWITCH_ID", 1)
INGRESS = envint("RC_INGRESS", required=True)
CPU = envint("RC_CPU", INGRESS)
RECIRC = envint("RC_RECIRC", CPU)
SRC = ipv4(os.environ.get("RC_SRC", "10.0.0.1"))
DST = ipv4(os.environ.get("RC_DST", "10.0.0.2"))
QP = envint("RC_QP", 1) & 0xFFFFFF
IDX = envint("RC_IDX", 7)
LEDGER = envint("RC_LEDGER", 0)
QCFG = envint("RC_QCFG", 1)
HCFG = envint("RC_HCFG", 10)
OLD = envint("RC_OLD", INGRESS)
NEW = envint("RC_NEW", INGRESS)
RNIC = envint("RC_RNIC", INGRESS)
PEER = envint("RC_PEER", CPU)
HOLD = envint("RC_HOLD", CPU)
FIFO = envint("RC_FIFO", RECIRC)
OLD_PATH = envint("RC_OLD_PATH", 1)
NEW_PATH = envint("RC_NEW_PATH", 2)
COST = envint("RC_COST", 7)
U = envint("RC_U", 100) & 0xFFFFFF
B = envint("RC_B", 107) & 0xFFFFFF

span = (B - U) & 0xFFFFFF
if span > 2048:
    # Kmax is much smaller than the RFC1982 half-space, so this also rejects
    # backwards/wrapped claims without relying on P4 8-bit truncation.
    raise SystemExit("forward RC_B-RC_U must be <= 2048 (KMAX_SPAN)")
if not 1 <= QCFG <= 16:
    raise SystemExit("RC_QCFG must be in [1,16] (positive bundle, QMAX)")
if not 1 <= HCFG <= 240:
    raise SystemExit("RC_HCFG must be in [1,240] (positive bundle, HMAX)")
if not 0 <= OLD_PATH <= 255 or not 0 <= NEW_PATH <= 255:
    raise SystemExit("RC_OLD_PATH/RC_NEW_PATH must be uint8")
if OLD_PATH == NEW_PATH:
    raise SystemExit("RC_OLD_PATH and RC_NEW_PATH must differ")
if not 0 <= COST <= 0xFFFF:
    raise SystemExit("RC_COST must be uint16")
if not 0 <= IDX < 4096:
    raise SystemExit("RC_IDX must fit CONTEXT_COUNT=4096")
if not 0 <= LEDGER < 64:
    raise SystemExit("RC_LEDGER must fit LEDGER_COUNT=64")

try:
    bfrt  # noqa: F821
except NameError:
    raise SystemExit("this script must run inside bfshell -b (embedded BFRT)")

bfrt.set_pipe(0xFFFF)
ig = getattr(getattr(getattr(bfrt, PROG), "pipe"), "RcIngress")

# role entry (re-install is idempotent)
try:
    ig.t_role.delete(ingress_port=INGRESS)
except Exception:
    pass
ig.t_role.add_with_a_role(ingress_port=INGRESS, role=ROLE,
                          switch_id=SWITCH_ID, cpu_port=CPU,
                          recirc_port=RECIRC)

# full-key context, installed once keyed by RC_CONTROL QP and once by BTH QP
# (fail-closed defaults are a_ctx_miss in both split tables).
for ctx_table in (ig.t_context_ctrl, ig.t_context_data):
    try:
        ctx_table.delete(ingress_port=INGRESS, src=SRC, dst=DST, qp=QP)
    except Exception:
        pass
    ctx_table.add_with_a_ctx(ingress_port=INGRESS, src=SRC, dst=DST, qp=QP,
                             ctx=IDX, ledger_idx=LEDGER,
                             q_cfg=QCFG, h_cfg=HCFG)

# per-context paths + committed boundary
try:
    ig.t_paths.delete(ctx=IDX)
except Exception:
    pass
ig.t_paths.add_with_a_paths(
    ctx=IDX, old_port=OLD, new_port=NEW, rnic_port=RNIC, peer_port=PEER,
    hold_port=HOLD, fifo_port=FIFO,
    expected_old_path=OLD_PATH, expected_new_path=NEW_PATH,
    expected_cost=COST)

# Source Gatekeeper PSN arithmetic barriers.
for table, action_name, args in (
    (ig.t_src_delta, "a_src_delta", {
        "boundary_u_hi": (U >> 16) & 0xFF,
        "boundary_u_lo": U & 0xFFFF,
    }),
    (ig.t_src_left, "a_src_left", {
        "boundary_b_hi": (B >> 16) & 0xFF,
        "boundary_b_lo": B & 0xFFFF,
    }),
):
    try:
        table.delete(ctx=IDX)
    except Exception:
        pass
    getattr(table, "add_with_" + action_name)(ctx=IDX, **args)

# RC_DATA insertion rewrite tables (action data avoids wide metadata PHV sources)
try:
    ig.t_rcdata_policy_paths.delete(ctx=IDX)
except Exception:
    pass
ig.t_rcdata_policy_paths.add_with_a_rcdata_policy_paths(ctx=IDX, path_new=NEW_PATH)
try:
    ig.t_rcdata_policy_u.delete(ctx=IDX)
except Exception:
    pass
try:
    ig.t_rcdata_const_hi.delete(ctx=IDX)
except Exception:
    pass
ig.t_rcdata_policy_u.add_with_a_rcdata_policy_u(
    ctx=IDX, path_old=OLD_PATH, boundary_u=U)
ig.t_rcdata_const_hi.add_with_a_rcdata_const_hi(
    ctx=IDX, expected_cost=COST)

print("RC_LEAF_CONTEXT_INSTALLED prog=%s role=%d in=%d ctx=%d ledger=%d "
      "bundle=(q=%d,h=%d) u=%d b=%d paths=(%d,%d,cost=%d)"
      % (PROG, ROLE, INGRESS, IDX, LEDGER, QCFG, HCFG, U, B,
         OLD_PATH, NEW_PATH, COST))
