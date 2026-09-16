#!/usr/bin/env python3
"""Host-side functional model of the rc_gate TNA pipeline verdict logic.

This is a zero-dependency executable specification of the same RFC1982
classification implemented across the RegisterAction, the gate_delta barrier
table, and the const ternary verdict_policy table in src/rc_gate.p4.  It does
NOT touch hardware; it pins the expected verdict distribution so the hardware
run (run_hw_test.sh) has a host-checkable oracle.

Run:  python3 tests/test_gate_verdict.py
"""
import sys

HALF = 1 << 23
WRAP = 1 << 24
SENTINEL = 0x7FFFFFFF

# Counter indices mirroring the CNT_* constants in the P4 program.
IN_ORDER, DUPLICATE, OLD_REORDER, FUTURE_GAP, CTX_MISS = 0, 1, 2, 3, 7


class Gate:
    """Model of one per-context gate word plus the ternary policy."""

    def __init__(self):
        self.state = SENTINEL  # unarmed sentinel

    def packet(self, psn, hit=True):
        if not hit:
            return CTX_MISS, self.state
        old = self.state
        if old == SENTINEL:
            # RegisterAction: first packet arms and stores psn + 1 (mod 2^24).
            self.state = (psn + 1) % WRAP
            return IN_ORDER, old
        delta = (psn - old) % WRAP  # gate_delta stage (mod 2^24)
        if delta == 0:
            # PSN equals the stored next-expected value: in-order, advance.
            self.state = (psn + 1) % WRAP
            return IN_ORDER, old
        if delta == WRAP - 1:
            return DUPLICATE, old  # exactly the immediately accepted PSN
        if delta < HALF:
            return FUTURE_GAP, old  # hole ahead (1..HALF-1); state untouched
        return OLD_REORDER, old    # serial-number "past"; state untouched


def run_seq(seq):
    g = Gate()
    counts = {0: 0, 1: 0, 2: 0, 3: 0, 7: 0}
    for psn in seq:
        verdict, _ = g.packet(psn)
        counts[verdict] += 1
    return counts, g.state


def check(name, seq, want_counts, want_state=None):
    counts, state = run_seq(seq)
    ok = counts == want_counts and (want_state is None or state == want_state)
    print("%s: counts=%s state=%s %s" % (name, counts, state,
                                         "ok" if ok else "FAIL"))
    if not ok:
        raise SystemExit(1)


def main():
    # Same sequence used by run_hw_test.sh:
    # 100 first(arm) -> 101 consecutive -> 101 duplicate
    # -> 105 gap (102..104 missing) -> 90 serial-number "past".
    check("hardware-seq", [100, 101, 101, 105, 90],
          {0: 2, 1: 1, 2: 1, 3: 1, 7: 0}, want_state=102)

    # After a gap, filling the missing PSNs in order releases in sequence.
    check("gap-fill", [100, 105, 101, 102, 103, 104, 105],
          {0: 6, 1: 0, 2: 0, 3: 1, 7: 0}, want_state=106)

    # RFC1982 wrap edge: accepting 2^24-1 stores expected 0; PSN 0 is in-order.
    check("wrap", [WRAP - 1, 0, 0], {0: 2, 1: 1, 2: 0, 3: 0, 7: 0},
          want_state=1)

    # A retransmission far behind the window is "old", never forwarded.
    check("old-after-progress", [100, 101, 102, 50],
          {0: 3, 1: 0, 2: 1, 3: 0, 7: 0})

    # Context lookup miss is fail-closed and never touches the gate.
    g = Gate()
    assert g.packet(100, hit=False)[0] == CTX_MISS and g.state == SENTINEL
    print("ctx-miss: ok")
    print("ALL GATE MODEL TESTS PASSED")


if __name__ == "__main__":
    main()
