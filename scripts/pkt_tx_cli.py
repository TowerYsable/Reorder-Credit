"""Build a ucli pkt_mgr pkt_tx batch for the Tofino2 hardware smoke test.

The generated frames enter through the CPU/PCIe injector path selected by the
chassis port map.  This generator is port agnostic: run_hw_test.sh installs a
context whose ingress_port matches RC_INGRESS and reads the pipe selected by
RC_PIPE.  The frame layout is Ethernet/IPv4/UDP/BTH with a 12-byte BTH, the
same parser contract used by src/rc_gate.p4.

This script uses only the Python standard library and prints a bfshell batch:

    ucli
    ..
    pkt_mgr
    pkt_tx_setup 0 0
    pkt_tx 0 54 0 1 1 <hex frame with PSN ...>
    ...
    exit / exit / exit

Environment:
  RC_PSNS  whitespace/comma separated PSNs, in order
           (default "100 101 101 105 90")
  RC_QP    BTH QP (default 1)
  RC_DPORT UDP destination port (default 4791; 4793 also parses)
"""
import os
import struct

PSNS = [int(x, 0) for x in
        os.environ.get("RC_PSNS", "100 101 101 105 90").replace(",", " ").split()]
QP = int(os.environ.get("RC_QP", "1"), 0) & 0xFFFFFF
DPORT = int(os.environ.get("RC_DPORT", "4791"), 0) & 0xFFFF


def frame(psn):
    eth = b"\x00\x11\x22\x33\x44\x55" + b"\x66\x77\x88\x99\xaa\xbb" + b"\x08\x00"
    l4_len = 8 + 12
    ip = struct.pack("!BBHHHBBH4s4s",
                     0x45, 0, 20 + l4_len, 0, 0, 64, 17, 0,
                     bytes([10, 0, 0, 1]), bytes([10, 0, 0, 2]))
    udp = struct.pack("!HHHH", 12341, DPORT, l4_len, 0)
    bth = struct.pack("!BBH", 0x04, 0, 0xFFFF)
    bth += struct.pack("!B", 0)
    bth += struct.pack("!I", QP)[1:]
    bth += struct.pack("!B", 0)
    bth += struct.pack("!I", psn & 0xFFFFFF)[1:]
    return eth + ip + udp + bth


lines = ["ucli", "..", "pkt_mgr", "pkt_tx_setup 0 0"]
for psn in PSNS:
    f = frame(psn)
    assert len(f) == 54, len(f)
    # pkt_tx <dev> <len> <cos> <batch_size> <batch_cnt> <hex>
    lines.append("pkt_tx 0 %d 0 1 1 %s" % (len(f), f.hex()))
lines += ["exit", "exit", "exit"]
print("\n".join(lines))
