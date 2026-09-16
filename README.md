# Tofino2 Reorder-Credit PSN-gate implementation

This directory is the native Intel Tofino2/T2NA implementation package for the
Reorder-Credit destination PSN Gate. It contains the P4 dataplane used by the
BF-SDE 9.7.0 prototype, build and deployment scripts, embedded BFRT
control-plane programs, a hardware smoke test, and host-side executable
oracles.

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
    +-- Makefile
    +-- README.md

## Host-only validation

The semantic checks do not require a switch and use only Python 3:

    make check test

Expected outputs include:

    SHELL_SYNTAX_OK
    ALL GATE MODEL TESTS PASSED
    PACKET_ENCODER_TEST_OK frames=5 bytes=54

The gate oracle covers the hardware smoke-test sequence, ordered gap fill,
PSN wraparound, old retransmission, and fail-closed context miss. The packet
encoder test checks the generated Ethernet/IPv4/UDP/BTH hardware-test frames.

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
