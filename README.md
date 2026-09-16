# Tofino2 Reorder-Credit PSN-gate implementation

This directory is the native Intel Tofino2/T2NA implementation package for the
Reorder-Credit destination PSN Gate. It contains the P4 dataplane used by the
BF-SDE 9.7.0 leaf prototype, build and deployment scripts, embedded BFRT
control-plane programs, hardware bring-up scripts, and host-side executable
oracles. It contains both the extracted PSN gate and the full-leaf dataplane.

## Implemented PSN-gate dataplane

The P4 target is built with:

    bf-p4c --target tofino2 --arch t2na --std p4-16

It implements:

- T2NA parsing of Tofino2 port metadata, Ethernet, IPv4, UDP destination port
  4791 or 4793, and the 12-byte BTH;
- full-key context matching on ingress port, IPv4 source, IPv4 destination,
  and BTH QP;
- a fail-closed default action for unconfigured contexts;
- one 32-bit state word per context: low 24 bits hold the next expected PSN
  and 0x7fffffff is the unarmed sentinel;
- one RegisterAction atomic transition for first-packet arming and exact
  next-PSN advance;
- a keyless inter-stage barrier that computes the 24-bit RFC1982 serial delta;
- a const ternary verdict table that forwards only first/in-order packets;
- hardware counters for in-order, duplicate, old reorder, future gap, and
  context-miss verdicts.

The verdict table is:

| Case | Condition | Dataplane result | Counter |
| --- | --- | --- | ---: |
| Unknown context | table miss | drop | 7 |
| First packet | old state is sentinel | arm and forward | 0 |
| In-order | delta is 0 | advance and forward | 0 |
| Duplicate | delta is 2^24-1 | drop | 1 |
| Future gap | 1 <= delta < 2^23 | drop | 3 |
| Old reorder | 2^23 <= delta < 2^24-1 | drop | 2 |

## Directory layout

    .
    +-- src/rc_gate.p4
    |     Native Tofino2/T2NA P4 program.
    +-- build_tofino2.sh
    |     Native BF-SDE 9.7.0 build wrapper.
    +-- deploy/load_rc_gate_tofino2.sh
    |     Install build artifacts and, with --restart, reload bf_switchd.
    +-- scripts/bfrt_setup.py
    |     Install one full-key context through embedded BFRT Python.
    +-- scripts/bfrt_reset.py
    |     Clear counters and return the watched register to sentinel.
    +-- scripts/bfrt_read.py
    |     Synchronize/read counters and the per-pipe gate register.
    +-- scripts/pkt_tx_cli.py
    |     Generate a ucli raw-frame batch for the hardware smoke test.
    +-- scripts/summarize_resources.py
    |     Convert BF-SDE logs into a human-readable placement summary.
    +-- tests/test_gate_verdict.py
    |     RFC1982 executable oracle.
    +-- tests/test_packet_encoder.py
    |     Check the generated Ethernet/IPv4/UDP/BTH test frames.
    +-- run_hw_test.sh
    |     Tofino2 hardware smoke-test driver.
    +-- src/rc_leaf.p4
    |     Full-leaf T2NA P4 program (Gatekeeper + dual-ledger arbiter
    |     + PSN gate + TM FIFO + fence).
    +-- build_tofino2_full.sh
    |     BF-SDE 9.7.0 build wrapper for the full leaf.
    +-- run_hw_test_leaf.sh
    |     Partial live bring-up emitter for the full leaf.
    +-- scripts/bfrt_leaf_setup.py
    |     Program role/context/ledger/ports/path/boundary/rewrite tables.
    +-- scripts/bfrt_leaf_reset.py
    |     Reset counters and per-context/ledger state for the full leaf.
    +-- scripts/bfrt_leaf_read.py
    |     Read owner/gatekeeper/boundary/cursor/fence/occupancy/ledger state.
    +-- scripts/pkt_leaf_tx_cli.py
    |     Emit data/tagged/control/marker uCLI frames for the full leaf.
    +-- tests/test_leaf_model.py
    |     Executable Python model/oracle of the full-leaf state machines.
    +-- tests/test_leaf_packet_encoder.py
    |     Full-leaf frame encoder checks (54/70/72/22 B).
    +-- tests/test_p4_static.py
    |     Source-only const-entry/action-arity and BFRT signature checks.
    +-- Makefile
    +-- README.md

## Host-only validation

The semantic checks do not require a switch and use only Python 3:

    make check test

Expected outputs include:

    SHELL_SYNTAX_OK
    ALL GATE MODEL TESTS PASSED
    PACKET_ENCODER_TEST_OK frames=5 bytes=54
    ALL LEAF MODEL TESTS PASSED
    ALL LEAF PACKET ENCODER TESTS PASSED
    P4_STATIC_ENTRY_ARITY_OK entries=158
    ALL P4 STATIC TESTS PASSED

The gate oracle covers the hardware smoke-test sequence, ordered gap fill,
PSN wraparound, old retransmission, and fail-closed context miss. The leaf
tests model the full-leaf state machines, the 54/70/72/22-byte frame families,
and source-level P4/BFRT consistency; they do not invoke bf-p4c.

## Native Tofino2 build

Run in a BF-SDE 9.7.0 Tofino2 environment:

    SDE_ROOT=/path/to/bf-sde ./build_tofino2.sh

Outputs are placed in build/tofino2, including pipe/tofino2.bin,
pipe/context.json, bf-rt.json, p4info.txt, compiler logs, resource summary,
and SHA256SUMS. The build script never installs the program or restarts
bf_switchd.

The context-index space is a compile-time parameter. The recorded gate
configuration uses 4,096 contexts:

    CONTEXT_COUNT=4096 SDE_ROOT=/path/to/bf-sde ./build_tofino2.sh

## Native full-leaf Tofino2 build

The full-leaf program includes the Gatekeeper, dual-ledger arbiter, PSN gate,
TM FIFO accounting, drain-marker fence, and RC envelope support:

    SDE_ROOT=/path/to/bf-sde ./build_tofino2_full.sh

Outputs are placed in build/tofino2_full. The same script accepts the
compile-time state sizes through CONTEXT_COUNT, LEDGER_COUNT, POOL_COUNT, and
POOL_FIFOS.

## Install and hardware smoke test

Installing and reloading P4 programs is disruptive, so reload is explicit:

    export SDE_ROOT=/path/to/bf-sde
    export PCIE_SYSFS=/sys/devices/.../0000:xx:00.0
    export PCIE_BUS=xx
    ./deploy/load_rc_gate_tofino2.sh
    ./deploy/load_rc_gate_tofino2.sh --restart --ports 1/0,2/0 --port-speed 100G

The CPU/PCIe injector port, ingress pipe, and front-panel egress port are
chassis dependent. Supply them when running the gate smoke test:

    RC_INGRESS=<cpu_dev_port>     RC_PIPE=<ingress_pipe>     RC_OUT=<egress_dev_port>     SDE_ROOT=/path/to/bf-sde     ./run_hw_test.sh

The injected sequence is 100, 101, 101, 105, 90. Expected hardware-visible
results are IN_ORDER=2, DUPLICATE=1, OLD_REORDER=1, FUTURE_GAP=1, and final
next-expected PSN 102.

## Scope

This package is the hardware PSN-gate component and its runtime contract. It
is intentionally separate from the workload harness and integrated TM/control
components used for the end-to-end paper evaluation. The gate program does
not by itself generate incast traffic, account for all 2.78 MB of leaf
control state, or reproduce the complete FCT campaign. Those require the full
six-leaf, 48-host testbed described in the paper.
