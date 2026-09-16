#!/usr/bin/env python3
"""Emit a ucli pkt_mgr pkt_tx batch for the full-leaf hardware smoke test.

Stdlib-only.  Generates three frame families understood by rc_leaf.p4:

  data    Ethernet/IPv4/UDP(4791)/BTH ordinary RoCEv2 frames (the source
          Gatekeeper encapsulates them into 4793 RC_DATA itself);
  tagged  Ethernet/IPv4/UDP(4793)/RC_DATA(16B)/BTH frames with opcode
          TAIL(1)/REROUTED(2), boundary u, nonce=grant;
  control Ethernet/IPv4/UDP(4794)/RC_CONTROL(30B) request/grant/claim/ack/
          clear/retire messages;
  marker  Ethernet(ethertype 0x88B5)/8-byte drain marker {"RCFN", ctx}.

Environment:
  RC_FAMILY   data|tagged|control|marker (default data)
  RC_PSNS     whitespace/comma PSNs for data/tagged (default "100 101 102")
  RC_OPCODE   tagged opcode 1=TAIL 2=REROUTED (default 2)
  RC_U        boundary PSN in the envelope (default 100)
  RC_GRANT    envelope nonce / control grant (default 1)
  RC_SUBTYPE  control subtype (default 1 REQUEST)
  RC_OLD_PATH/RC_NEW_PATH/RC_COST  control path/cost context
              (defaults 1/2/7, matching bfrt_leaf_setup.py)
  RC_QTOK/RC_HCRED  control queue/holding bundle (defaults 1/10)
  RC_CTX      context index for a marker (default 7)
  RC_QP       BTH QP (default 1)
  RC_DPORT    UDP dport override (default chosen per family)
  RC_SRC/RC_DST/RC_DMAC/RC_SMAC dotted/hex addresses
"""
import os
import struct
import sys


def ip(text, default):
    if not text:
        text = default
    return b"".join(struct.pack("B", int(x)) for x in text.split("."))


def mac(text, default):
    t = (text or default).replace(":", "")
    return bytes.fromhex(t)


def psns():
    raw = os.environ.get("RC_PSNS", "100 101 102").replace(",", " ")
    return [int(x, 0) for x in raw.split()]


def ipv4_header(src, dst, payload_len, ident=0):
    ver_ihl = 0x45
    tos = 0
    total = 20 + 8 + payload_len
    flags_frag = 0
    ttl = 64
    proto = 17
    cksum = 0  # computed below
    head = struct.pack("!BBHHHBBH4s4s", ver_ihl, tos, total, ident,
                       flags_frag, ttl, proto, cksum, src, dst)
    # IPv4 header checksum
    s = 0
    for i in range(0, len(head), 2):
        s += (head[i] << 8) | head[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    cksum = (~s) & 0xFFFF
    return struct.pack("!BBHHHBBH4s4s", ver_ihl, tos, total, ident,
                       flags_frag, ttl, proto, cksum, src, dst)


def udp_header(sport, dport, payload_len):
    return struct.pack("!HHHH", sport, dport, 8 + payload_len, 0)


def bth(qp, psn):
    # 12-byte BTH: opcode(1) flags(1) pkey(2) rsvd0(1)|QP(3) rsvd1(1)|PSN(3)
    return (struct.pack('!BBH', 0, 0, 0xFFFF)
            + struct.pack('!B', 0) + struct.pack('!I', qp & 0xFFFFFF)[1:]
            + struct.pack('!B', 0) + struct.pack('!I', psn & 0xFFFFFF)[1:])



def rc_data(opcode, u, grant, end=0, old_path=1, new_path=2, cost=7):
    """16-byte RC_DATA envelope.
    byte0 = version(4)=1 | opcode(4); byte1 = eflags(bit0=END);
    bytes2..4 boundary_psn; bytes5..6 old/new path; bytes7..8 cost;
    bytes9..10 epoch=1; bytes11..13 nonce(grant); bytes14..15 reserved.
    """
    b0 = 0x10 | (opcode & 0x0F)
    return (struct.pack("!BB", b0, 0x01 if end else 0x00)
            + struct.pack("!I", u & 0xFFFFFF)[1:]
            + struct.pack("!BBH", old_path, new_path, cost)
            + struct.pack("!H", 1)
            + struct.pack("!I", grant & 0xFFFFFF)[1:]
            + struct.pack("!H", 0))


def rc_control(subtype, grant, u, b, qp, old_path, new_path, cost,
               qtok, hcred):
    # 30-byte carrier
    return struct.pack(
        "!BBHBBH", 1, subtype, 1, 0, 0, 1) \
        + struct.pack("!I", qp & 0xFFFFFF)[1:] \
        + struct.pack("!I", grant & 0xFFFFFF)[1:] \
        + struct.pack("!I", u & 0xFFFFFF)[1:] \
        + struct.pack("!I", b & 0xFFFFFF)[1:] \
        + struct.pack("!BBHHHH", old_path, new_path, cost, qtok, hcred, 0)


def frame_data(qp, psn, dport, src, dst, payload_after=0):
    b = bth(qp, psn) + b"\x00" * payload_after
    udp = udp_header(12345, dport, len(b))
    iph = ipv4_header(src, dst, len(udp) + len(b))
    return udp, iph, b


def build():
    fam = os.environ.get("RC_FAMILY", "data")
    qp = int(os.environ.get("RC_QP", "1"), 0) & 0xFFFFFF
    u = int(os.environ.get("RC_U", "100"), 0) & 0xFFFFFF
    grant = int(os.environ.get("RC_GRANT", "1"), 0) & 0xFFFFFF
    old_path = int(os.environ.get("RC_OLD_PATH", "1"), 0) & 0xFF
    new_path = int(os.environ.get("RC_NEW_PATH", "2"), 0) & 0xFF
    cost = int(os.environ.get("RC_COST", "7"), 0) & 0xFFFF
    qtok = int(os.environ.get("RC_QTOK", "1"), 0) & 0xFFFF
    hcred = int(os.environ.get("RC_HCRED", "10"), 0) & 0xFFFF
    src = ip(os.environ.get("RC_SRC"), "10.0.0.1")
    dst = ip(os.environ.get("RC_DST"), "10.0.0.2")
    dmac = mac(os.environ.get("RC_DMAC"), "001122334455")
    smac = mac(os.environ.get("RC_SMAC"), "66778899aabb")
    out = []

    def emit(eth_type, udp_bytes, iph_bytes, body):
        eth = dmac + smac + struct.pack("!H", eth_type)
        pkt = eth
        if iph_bytes is not None:
            pkt += iph_bytes + udp_bytes + body
        else:  # raw marker body follows Ethernet
            pkt += body
        hexs = "".join("%02x" % c for c in pkt)
        out.append("pkt_tx 0 %d 0 1 1 %s" % (len(pkt), hexs))

    if fam == "marker":
        ctx = int(os.environ.get("RC_CTX", "7"), 0)
        body = struct.pack("!II", 0x5243464E, ctx)  # "RCFN"
        emit(0x88B5, b"", None, body)
    elif fam == "control":
        sub = int(os.environ.get("RC_SUBTYPE", "1"), 0)
        b = int(os.environ.get("RC_B", str(u + 7)), 0) & 0xFFFFFF
        body = rc_control(sub, grant, u, b, qp, old_path, new_path,
                          cost, qtok, hcred)
        dport = 4794
        udp = udp_header(12345, dport, len(body))
        iph = ipv4_header(src, dst, len(udp) + len(body))
        emit(0x0800, udp, iph, body)
    elif fam == "tagged":
        op = int(os.environ.get("RC_OPCODE", "2"), 0)
        for psn in psns():
            env = rc_data(
                op, u, grant,
                end=(1 if psn == int(
                    os.environ.get("RC_B", str(u + 7)), 0) else 0),
                old_path=old_path, new_path=new_path, cost=cost)
            body = env + bth(qp, psn)
            dport = 4793
            udp = udp_header(12345, dport, len(body))
            iph = ipv4_header(src, dst, len(udp) + len(body))
            emit(0x0800, udp, iph, body)
    else:
        dport = int(os.environ.get("RC_DPORT", "4791"), 0)
        for psn in psns():
            udp, iph, body = frame_data(qp, psn, dport, src, dst)
            emit(0x0800, udp, iph, body)

    lines = ["ucli", "..", "pkt_mgr", "pkt_tx_setup 0 0"]
    lines += out
    lines += ["exit", "exit", "exit"]
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    sys.stdout.write(build())
