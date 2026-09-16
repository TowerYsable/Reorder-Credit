#!/usr/bin/env python3
"""Host-only test for the ucli raw-frame generator.

This does not touch a switch: it runs scripts/pkt_tx_cli.py, parses the
generated ucli batch, and checks that each line carries one 54-byte
Ethernet/IPv4/UDP/BTH frame with the requested PSN.
"""
import os
import struct
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT = os.path.join(ROOT, "scripts", "pkt_tx_cli.py")
PSNS = [100, 101, 101, 105, 90]

env = os.environ.copy()
env["RC_PSNS"] = " ".join(map(str, PSNS))
env["RC_QP"] = "1"
env["RC_DPORT"] = "4791"
out = subprocess.check_output([sys.executable, SCRIPT], env=env, text=True)
frames = []
for line in out.splitlines():
    if not line.startswith("pkt_tx "):
        continue
    parts = line.split()
    if len(parts) != 7:
        raise SystemExit("bad pkt_tx line: %r" % line)
    if parts[2:6] != ["54", "0", "1", "1"]:
        raise SystemExit("bad ucli arguments: %r" % line)
    frames.append(bytes.fromhex(parts[6]))

if len(frames) != len(PSNS):
    raise SystemExit("expected %d frames, got %d" % (len(PSNS), len(frames)))

for frame, psn in zip(frames, PSNS):
    if len(frame) != 54:
        raise SystemExit("frame length is %d, expected 54" % len(frame))
    if frame[12:14] != b"\x08\x00":
        raise SystemExit("EtherType is not IPv4")
    if frame[23] != 17:
        raise SystemExit("IP protocol is not UDP")
    dport = struct.unpack("!H", frame[36:38])[0]
    qp = struct.unpack("!I", b"\x00" + frame[47:50])[0]
    got_psn = struct.unpack("!I", b"\x00" + frame[51:54])[0]
    if dport != 4791 or qp != 1 or got_psn != psn:
        raise SystemExit("bad frame dport=%d qp=%d psn=%d want psn=%d"
                         % (dport, qp, got_psn, psn))

print("PACKET_ENCODER_TEST_OK frames=%d bytes=54" % len(frames))
