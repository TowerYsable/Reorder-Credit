#!/usr/bin/env python3
"""Host-only test for the full-leaf ucli raw-frame generator.

Does not touch a switch: runs scripts/pkt_leaf_tx_cli.py for the data,
tagged, control and marker families, parses the generated ucli batch and
checks every Ethernet/IPv4/UDP/(RC_DATA|RC_CONTROL)/BTH or marker frame.

Run: python3 tests/test_leaf_packet_encoder.py
"""
import os
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "pkt_leaf_tx_cli.py")


def gen(env):
    e = dict(os.environ)
    e.update(env)
    out = subprocess.check_output([sys.executable, SCRIPT], env=e, text=True)
    return [l for l in out.splitlines() if l.startswith("pkt_tx ")]


def frame(line):
    return bytes.fromhex(line.split()[-1])


def ipv4_cksum_ok(ip):
    s = 0
    for i in range(0, len(ip), 2):
        s += (ip[i] << 8) | ip[i + 1]
    while s >> 16:
        s = (s & 0xFFFF) + (s >> 16)
    return (s & 0xFFFF) == 0xFFFF


def main():
    # data: 14 eth + 20 ip + 8 udp + 12 BTH = 54 bytes, dport 4791
    for i, psn in enumerate([100, 101, 102]):
        r = frame(gen({"RC_FAMILY": "data", "RC_QP": "1",
                       "RC_PSNS": "100 101 102"})[i])
        assert len(r) == 54, len(r)
        assert struct.unpack("!H", r[12:14])[0] == 0x0800
        assert struct.unpack("!H", r[36:38])[0] == 4791
        bth = r[42:54]
        assert int.from_bytes(bth[5:8], "big") == 1
        assert int.from_bytes(bth[9:12], "big") == psn
        assert ipv4_cksum_ok(r[14:34])
    print("DATA_FAMILY_TEST_OK frames=3 bytes=54")

    # tagged: +16-byte envelope = 70 bytes, dport 4793, opcode/u/nonce
    lines = gen({"RC_FAMILY": "tagged", "RC_OPCODE": "2", "RC_U": "100",
                 "RC_GRANT": "5", "RC_PSNS": "101 107", "RC_B": "107"})
    assert len(lines) == 2
    r0, r1 = frame(lines[0]), frame(lines[1])
    for r in (r0, r1):
        assert len(r) == 70, len(r)
        assert struct.unpack("!H", r[36:38])[0] == 4793
        env = r[42:58]
        assert (env[0] >> 4) == 1 and (env[0] & 0xF) == 2
        assert int.from_bytes(env[2:5], "big") == 100
        assert env[5] == 1 and env[6] == 2
        assert int.from_bytes(env[7:9], "big") == 7
        assert int.from_bytes(env[11:14], "big") == 5
        bth = r[58:70]
        assert int.from_bytes(bth[5:8], "big") == 1
    assert (r0[43] & 1) == 0          # 101 is not END
    assert (r1[43] & 1) == 1          # PSN b=107 carries END
    assert int.from_bytes(r1[58 + 9:58 + 12], "big") == 107
    print("TAGGED_FAMILY_TEST_OK frames=2 bytes=70 end_at_b")

    # control: 14+20+8+30 = 72 bytes, dport 4794, 30-byte carrier
    r = frame(gen({"RC_FAMILY": "control", "RC_SUBTYPE": "3",
                   "RC_GRANT": "5", "RC_U": "100", "RC_B": "107"})[0])
    assert len(r) == 72, len(r)
    assert struct.unpack("!H", r[36:38])[0] == 4794
    c = r[42:72]
    assert c[0] == 1 and c[1] == 3            # version, SPEND_CLAIM
    assert int.from_bytes(c[8:11], "big") == 1   # QP
    assert int.from_bytes(c[11:14], "big") == 5  # grant
    assert int.from_bytes(c[14:17], "big") == 100  # u
    assert int.from_bytes(c[17:20], "big") == 107  # b
    assert c[20] == 1 and c[21] == 2
    assert int.from_bytes(c[22:24], "big") == 7
    assert int.from_bytes(c[24:26], "big") == 1   # default q token
    assert int.from_bytes(c[26:28], "big") == 10  # default h credits
    print("CONTROL_FAMILY_TEST_OK bytes=72 subtype=SPEND_CLAIM")

    # marker: 14 eth + 8 marker = 22 bytes, ethertype 0x88B5, "RCFN", ctx
    r = frame(gen({"RC_FAMILY": "marker", "RC_CTX": "7"})[0])
    assert len(r) == 22, len(r)
    assert struct.unpack("!H", r[12:14])[0] == 0x88B5
    assert r[14:18] == b"RCFN"
    assert struct.unpack("!I", r[18:22])[0] == 7
    print("MARKER_FAMILY_TEST_OK bytes=22")
    print("ALL LEAF PACKET ENCODER TESTS PASSED")


if __name__ == "__main__":
    main()
