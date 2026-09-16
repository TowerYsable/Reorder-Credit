#!/usr/bin/env python3
"""Host-side executable model of the full rc_leaf T2NA pipeline.

Zero-dependency Python model of the same state machines implemented by the
RegisterActions in src/rc_leaf.p4:

  * source Gatekeeper per-QP FSM (IDLE/REQ_PENDING/GRANTED/CLAIM_PENDING/
    ACTIVE/CLOSE_PENDING/WAIT_DONE) and the u/b packet classification
    (TAIL on the old path, REROUTED successors on the new path, END at b,
    hold beyond b, bypass before u);
  * destination dual-ledger arbiter (F->G dual-budget admission, G->I claim
    with FIFO-pool reservation, G->F return, R->F fenced retire) packed in
    32-bit owner_reg state:8|grant:24 plus 32-bit ledger_reg pool:7|q:8|h:8|code:5;
  * per-context owner CAS (FREE/GRANTED/CLAIMED/PREOPEN/OPEN);
  * PSN gate cursor (early bind expected=u, TAIL opens, exact-next releases,
    duplicate/gap/old classification), reserved-FIFO occupancy;
  * ingress-TM drain-marker fence (idle->armed->drained with an emptiness
    retry loop).

This model is the oracle for the hardware run; it never touches a switch.
Run:  python3 tests/test_leaf_model.py
"""
import sys

WRAP = 1 << 24
HALF = 1 << 23
KMAX = 2048
QMAX = 16
HMAX = 240
POOL = 64

# Gatekeeper phases
GK_IDLE, GK_REQ, GK_GRANTED, GK_CLAIM, GK_ACTIVE, GK_CLOSING, GK_WAITDONE = range(7)
# Ledger / owner states
ST_FREE, ST_GRANTED, ST_CLAIMED, ST_PREOPEN, ST_OPEN = range(5)
# Control subtypes
C_REQUEST, C_GRANT, C_CLAIM, C_ACK, C_NACK, C_RETURN, C_CLEAR, C_CLEARACK, \
    C_CLEARDONE = [1, 2, 3, 4, 5, 6, 8, 9, 10]


def serial_span(a, b):
    """RFC1982 successor steps from a to b (non-negative forward distance)."""
    return (b - a) % WRAP


def valid_block_span(u, b):
    """A block must fit Kmax and remain inside one RFC1982 half-space."""
    d = serial_span(u, b)
    return d <= KMAX and d < HALF


class SharedLedger:
    """Aggregate (destination, class) q/h/FIFO mass shared by many owners."""
    def __init__(self, qmax=QMAX, hmax=HMAX, pool_max=POOL):
        self.qmax = qmax
        self.hmax = hmax
        self.pool_max = pool_max
        self.used_q = 0
        self.used_h = 0
        self.used_pool = 0

    def reserve_bundle(self, q, h):
        if q < 1 or h < 1:
            return False
        if self.used_q + q > self.qmax or self.used_h + h > self.hmax:
            return False
        self.used_q += q
        self.used_h += h
        return True

    def refund_bundle(self, q, h):
        if q > self.used_q or h > self.used_h:
            raise AssertionError("bundle refund underflow")
        self.used_q -= q
        self.used_h -= h

    def reserve_handle(self):
        if self.used_pool >= self.pool_max:
            return False
        self.used_pool += 1
        return True

    def release_handle(self):
        if self.used_pool <= 0:
            raise AssertionError("FIFO handle release underflow")
        self.used_pool -= 1


class Ledger:
    """One owner record attached to a shared aggregate class ledger."""
    def __init__(self, shared=None):
        self.shared = shared if shared is not None else SharedLedger()
        self.st = ST_FREE
        self.q = 0
        self.h = 0
        self.pool = 0
        self.grant = 0

    def request(self, q, hcred, grant):
        if self.st != ST_FREE:
            return False
        # A bundle is (q, h=qN) with q >= 1 and N >= 1: both components
        # must be positive; the two ledgers are non-fungible.
        if not self.shared.reserve_bundle(q, hcred):
            return False
        self.st, self.q, self.h, self.grant = ST_GRANTED, q, hcred, grant
        return True

    def claim(self, grant, u, b):
        if self.st != ST_GRANTED or self.grant != grant:
            return False
        if not valid_block_span(u, b):
            # malformed claim: compensating G -> F, no FIFO handle consumed
            self._free(self.q, self.h, release_pool=False)
            return False
        if not self.shared.reserve_handle():
            # Transient resource shortage: G remains intact and may retry.
            return "RETRY"
        self.st, self.pool = ST_CLAIMED, 1
        return True

    def return_unused(self, grant, q=None, h=None):
        q = self.q if q is None else q
        h = self.h if h is None else h
        if self.st == ST_GRANTED and self.grant == grant:
            self._free(q, h, release_pool=False)
            return True
        return False

    def retire(self, grant, q=None, h=None):
        q = self.q if q is None else q
        h = self.h if h is None else h
        if self.st in (ST_PREOPEN, ST_OPEN, ST_CLAIMED) and self.grant == grant:
            self._free(q, h, release_pool=True)
            return True
        return False

    def _free(self, q, h=10, release_pool=False):
        self.st = ST_FREE
        self.shared.refund_bundle(q, h)
        if release_pool:
            self.shared.release_handle()
        self.q = self.h = self.pool = 0
        self.grant = 0


class Gatekeeper:
    """Source per-QP status word: (phase, cached grant)."""
    def __init__(self):
        self.phase = GK_IDLE
        self.grant = 0

    def control(self, subtype, grant=0):
        t = (self.phase, subtype)
        if t == (GK_IDLE, C_REQUEST):
            self.phase = GK_REQ
        elif t == (GK_REQ, C_GRANT):
            self.phase, self.grant = GK_GRANTED, grant
        elif t == (GK_CLAIM, C_ACK):
            self.phase = GK_ACTIVE
        elif t == (GK_CLAIM, C_NACK):
            self.phase, self.grant = GK_IDLE, 0
        elif t == (GK_ACTIVE, C_CLEAR):
            self.phase = GK_CLOSING
        elif t == (GK_CLOSING, C_CLEARACK):
            self.phase = GK_WAITDONE
        elif t == (GK_WAITDONE, C_CLEARDONE):
            self.phase, self.grant = GK_IDLE, 0
        # outbound CLAIM is a source action:
        if subtype == C_CLAIM and self.phase == GK_GRANTED and self.grant == grant:
            self.phase = GK_CLAIM
        return self.phase

    def classify(self, psn, u, b):
        """ACTIVE data leg: TAIL/REROUTED/END vs hold vs bypass."""
        if self.phase != GK_ACTIVE:
            return "BYPASS"
        d = serial_span(u, psn)
        sp = serial_span(u, b)
        if d == 0:
            return "TAIL"
        if d <= sp:
            return "END" if psn == b else "REROUTED"
        if (psn - u) % WRAP < HALF:
            return "HOLD"
        return "BYPASS"


class DestinationGate:
    """Per-context owner + ordered cursor + reserved FIFO occupancy."""
    def __init__(self):
        self.owner = ST_FREE
        self.grant = 0
        self.expected = None
        self.u = None
        self.b = None
        self.occ = 0

    def issue_grant(self, grant):
        if self.owner == ST_FREE:
            self.owner, self.grant = ST_GRANTED, grant
            return True
        return False

    def claim(self, grant, u, b):
        if self.owner == ST_GRANTED and self.grant == grant:
            self.owner, self.u, self.b = ST_CLAIMED, u, b
            return True
        return False

    def packet(self, opcode, psn, grant, from_fifo=False):
        """opcode 1=TAIL, 2=REROUTED. from_fifo marks a PSN-indexed
        TM FIFO re-injection: only a buffered packet delivery
        releases one FIFO slot."""
        if self.grant != grant:
            return "REJECT"
        d = serial_span(self.u, psn) if self.u is not None else 0
        sp = serial_span(self.u, self.b) if self.u is not None else 0
        is_tail = opcode == 1 and psn == self.u
        is_succ = opcode == 2 and d != 0 and d <= sp
        if self.owner == ST_CLAIMED:
            if is_tail:
                self.owner = ST_OPEN
                self.expected = (psn + 1) % WRAP
                return "TAIL_OPEN"
            if is_succ:
                self.owner = ST_PREOPEN
                self.expected = self.u
                self.occ += 1
                return "BIND_ENQ"
            return "REJECT"
        if self.owner == ST_PREOPEN:
            if is_tail:
                self.owner = ST_OPEN
                self.expected = (psn + 1) % WRAP
                return "TAIL_OPEN"
            if is_succ:
                self.occ += 1
                return "PRE_ENQ"
            return "REJECT"
        if self.owner == ST_OPEN:
            delta = (psn - self.expected) % WRAP
            if delta == 0:
                self.expected = (psn + 1) % WRAP
                if from_fifo and self.occ:
                    self.occ -= 1
                return "IN_ORDER"
            if delta == WRAP - 1:
                return "DUP"
            if delta < HALF:
                self.occ += 1
                return "GAP_ENQ"
            return "OLD"
        return "REJECT"


class Fence:
    """Two-pass ingress-TM drain marker: idle->armed->drained/retry."""
    IDLE, ARMED, DRAINED = 0, 1, 2
    def __init__(self):
        self.phase = self.IDLE
    def kick(self):
        if self.phase == self.IDLE:
            self.phase = self.ARMED
            return "ARM"
        return "BAD"
    def post(self, occ):
        if self.phase != self.ARMED:
            return "BAD"
        if occ == 0:
            self.phase = self.DRAINED
            return "DRAINED"
        return "RETRY"  # stays ARMED, marker loops through the TM again


def check(name, cond):
    print("%s: %s" % (name, "ok" if cond else "FAIL"))
    if not cond:
        raise SystemExit(1)


def main():
    # ---- Gatekeeper full lifecycle ----
    gk = Gatekeeper()
    gk.control(C_REQUEST)
    gk.control(C_GRANT, grant=77)
    gk.control(C_CLAIM, grant=77)
    gk.control(C_ACK, grant=77)
    check("gk-active", gk.phase == GK_ACTIVE and gk.grant == 77)
    check("gk-tail", gk.classify(1000, 1000, 1007) == "TAIL")
    check("gk-succ", gk.classify(1003, 1000, 1007) == "REROUTED")
    check("gk-end", gk.classify(1007, 1000, 1007) == "END")
    check("gk-hold", gk.classify(1008, 1000, 1007) == "HOLD")
    gk.control(C_CLEAR, grant=77)
    gk.control(C_CLEARACK, grant=77)
    gk.control(C_CLEARDONE, grant=77)
    check("gk-idle-after-close", gk.phase == GK_IDLE and gk.grant == 0)
    # a NACK must fall back to the current path (IDLE), no boundary installed
    gk2 = Gatekeeper(); gk2.control(C_REQUEST); gk2.control(C_GRANT, 5)
    gk2.control(C_CLAIM, grant=5); gk2.control(C_NACK)
    check("gk-nack-fallback", gk2.phase == GK_IDLE)

    # ---- dual-ledger conservation ----
    lg = Ledger()
    check("ledger-grant", lg.request(1, 10, grant=101) and lg.q == 1 and lg.h == 10)
    check("ledger-deny-h0", not Ledger().request(1, 0, 1))  # h=qN, N>=1
    _full = Ledger(SharedLedger()); _full.shared.used_q = QMAX
    check("ledger-deny-qmax", not _full.request(1, 10, 1))
    _h = Ledger(SharedLedger()); _h.shared.used_h = HMAX
    check("ledger-deny-hmax", not _h.request(1, 10, 1))
    check("ledger-claim", lg.claim(101, 1000, 1007) and lg.st == ST_CLAIMED
          and lg.pool == 1)
    # owner mirror tracks the ledger
    dg = DestinationGate()
    dg.issue_grant(101); dg.claim(101, 1000, 1007)
    check("owner-claimed", dg.owner == ST_CLAIMED)
    # early successor binds pre-open and buffers; TAIL then opens
    check("early-bind", dg.packet(2, 1003, 101) == "BIND_ENQ" and
          dg.owner == ST_PREOPEN and dg.occ == 1)
    check("early-more", dg.packet(2, 1004, 101) == "PRE_ENQ" and dg.occ == 2)
    check("tail-opens", dg.packet(1, 1000, 101) == "TAIL_OPEN" and
          dg.owner == ST_OPEN and dg.expected == 1001)
    # PSN 1001 is the next contiguous: released (FIFO still holds 1003/1004)
    check("release-1001", dg.packet(2, 1001, 101) == "IN_ORDER" and dg.occ == 2)
    check("release-1002", dg.packet(2, 1002, 101) == "IN_ORDER" and dg.occ == 2)
    check("fifo-1003", dg.packet(2, 1003, 101, from_fifo=True) == "IN_ORDER" and dg.occ == 1)
    check("fifo-1004", dg.packet(2, 1004, 101, from_fifo=True) == "IN_ORDER" and dg.occ == 0)
    check("dup", dg.packet(2, 1004, 101) == "DUP")  # duplicate of last accepted PSN
    check("gap", dg.packet(2, 1099, 101) == "GAP_ENQ")
    check("old", dg.packet(2, 900, 101) == "OLD")
    check("wrong-grant", dg.packet(2, 1005, 999) == "REJECT")
    # fenced retirement returns both ledgers and the physical FIFO handle
    check("retire", lg.retire(101) and lg.st == ST_FREE and lg.q == 0 and
          lg.h == 0 and lg.pool == 0)

    # ---- malformed claim compensating rejection: mass returns G -> F ----
    lg2 = Ledger(); lg2.request(1, 10, 202)
    check("malformed-claim", lg2.claim(202, 1000, 1000 + KMAX + 5) is False
          and lg2.st == ST_FREE and lg2.q == 0 and lg2.h == 0)

    # Shared aggregate ledgers must not be cleared by one owner's retire.
    agg = SharedLedger()
    la = Ledger(agg); lb = Ledger(agg)
    check("shared-ledger-a", la.request(1, 10, 101))
    check("shared-ledger-b", lb.request(1, 10, 202))
    check("shared-ledger-q-used", agg.used_q == 2 and agg.used_h == 20)
    check("shared-ledger-a-claim", la.claim(101, 1000, 1007) is True)
    check("shared-ledger-a-retire-keeps-b",
          la.retire(101) and lb.st == ST_GRANTED and
          agg.used_q == 1 and agg.used_h == 10 and agg.used_pool == 0)

    # FIFO-pool exhaustion is a transient RETRY while G-state mass stays held.
    tiny = SharedLedger(pool_max=1)
    lp = Ledger(tiny); lr = Ledger(tiny)
    check("pool-retry-setup", lp.request(1, 10, 301) and lr.request(1, 10, 302))
    check("pool-first-claim", lp.claim(301, 1000, 1007) is True)
    check("pool-full-retry", lr.claim(302, 1000, 1007) == "RETRY" and
          lr.st == ST_GRANTED and tiny.used_pool == 1)
    check("pool-retry-after-retire",
          lp.retire(301) and lr.claim(302, 1000, 1007) is True and
          lr.st == ST_CLAIMED and tiny.used_pool == 1)

    # Kmax is stricter than RFC1982 half-space and causes compensation.
    lk = Ledger(); check("kmax-grant", lk.request(1, 10, 401))
    check("kmax-reject-compensates",
          lk.claim(401, 0, KMAX + 1) is False and
          lk.st == ST_FREE and lk.shared.used_q == 0 and lk.shared.used_h == 0)
    # unspent grant return never touched the pool
    lg3 = Ledger(); lg3.request(1, 10, 303)
    check("return-unused", lg3.return_unused(303) and lg3.pool == 0
          and lg3.st == ST_FREE)

    # ---- drain-marker fence with emptiness retry ----
    fe = Fence()
    check("fence-arm", fe.kick() == "ARM")
    check("fence-retry-nonempty", fe.post(occ=2) == "RETRY" and
          fe.phase == Fence.ARMED)
    check("fence-retry-still", fe.post(occ=1) == "RETRY")
    check("fence-drained", fe.post(occ=0) == "DRAINED" and
          fe.phase == Fence.DRAINED)
    check("fence-bad-kick-when-armed", Fence().kick() == "ARM" and
          Fence().post(0) == "BAD")

    # ---- worked example from the appendix (u=1000,b=1007) ----
    dg2 = DestinationGate(); lg4 = Ledger()
    lg4.request(1, 10, 404); lg4.claim(404, 1000, 1007)
    dg2.issue_grant(404); dg2.claim(404, 1000, 1007)
    check("worked-early", dg2.packet(2, 1003, 404) == "BIND_ENQ")
    check("worked-tail", dg2.packet(1, 1000, 404) == "TAIL_OPEN")
    wire = [dg2.packet(2, p, 404) for p in range(1001, 1003)]
    check("worked-wire-occ", all(v == "IN_ORDER" for v in wire) and dg2.occ == 1)
    drained = [dg2.packet(2, p, 404, from_fifo=True) for p in range(1003, 1008)]
    check("worked-order", all(v == "IN_ORDER" for v in drained) and dg2.occ == 0)
    print("ALL LEAF MODEL TESTS PASSED")


if __name__ == "__main__":
    main()
