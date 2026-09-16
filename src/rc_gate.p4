/*
 * Reorder-Credit destination PSN Gate, native Intel Tofino2/T2NA.
 *
 * This P4 program is the hardware-resident PSN-gate component from the
 * BF-SDE 9.7.0 Reorder-Credit leaf prototype described in the paper.  The
 * source leaf prototype combines a Gatekeeper, serialized ledger updates,
 * PSN-indexed TM buffering, and an ingress-TM drain fence; this extracted
 * hardware dataplane contains the destination ordering primitive and its
 * control-plane/counter contract so that the atomic PSN decision can be
 * reviewed and independently built.
 *
 * It implements, in native Tofino2 primitives:
 *   - parser: Tofino2 port metadata, then Ethernet/IPv4/UDP dst-port 4791
 *     (RoCEv2) or 4793 (RC_DATA) -> the 12-byte BTH;
 *   - a CP-programmed full-key (ingress port, IP src, IP dst, QP) context
 *     table with a fail-closed default drop;
 *   - one per-context 32-bit state word (low 24 bits = next-expected PSN,
 *     0x7FFFFFFF = unarmed sentinel) advanced by one atomic RegisterAction.
 *     Whole-word operations only, with the two comparisons state == UNARMED
 *     and state == incoming PSN; in-order is exact equality there (RFC1982
 *     delta == 0).  The 24-bit modular subtraction lives in the later
 *     stateless barrier stage and wraps modulo 2^24 exactly;
 *   - a keyless stage barrier that recomputes the 24-bit serial delta from
 *     the OLD state word returned by the RegisterAction;
 *   - a const ternary policy table classifying in-order / duplicate /
 *     old-reorder / future-gap by masks; only in-order is forwarded.
 *
 * Atomic transition and RFC1982 wrap semantics are pinned by
 * tests/test_gate_verdict.py and exercised by run_hw_test.sh on a configured
 * Tofino2 pipeline.
 *
 * Scope: this extracted gate does not itself contain the source Gatekeeper,
 * dual-ledger arbiter, packet-byte TM FIFO, recirculated drain marker, RC
 * envelope insertion/removal, or checksum/ICRC rewrite.  Those prototype
 * components belong to the surrounding leaf pipeline/control-plane/TM
 * integration described in the paper; this file is the hardware PSN decision
 * path and is intentionally small enough to audit against Appendix mapping.
 */
#include <t2na.p4>

#ifndef CONTEXT_COUNT
#define CONTEXT_COUNT 4096
#endif

const bit<16> ETHERTYPE_IPV4  = 16w0x0800;
const bit<8>  IP_PROTO_UDP    = 8w17;
const bit<16> UDP_ROCE_PORT   = 16w4791;
const bit<16> UDP_RCDATA_PORT = 16w4793;

/* Counter index for each outcome (slot 7 is context miss). */
const bit<32> CNT_IN_ORDER    = 32w0;
const bit<32> CNT_DUPLICATE   = 32w1;
const bit<32> CNT_OLD_REORDER = 32w2;
const bit<32> CNT_FUTURE_GAP  = 32w3;
const bit<32> CNT_CTX_MISS    = 32w7;

typedef bit<48> mac_addr_t;

header ethernet_h { mac_addr_t dst; mac_addr_t src; bit<16> ether_type; }
header ipv4_h {
    bit<4>  version; bit<4> ihl; bit<8> diffserv; bit<16> total_len;
    bit<16> identification; bit<3> flags; bit<13> frag_offset;
    bit<8>  ttl; bit<8> protocol; bit<16> hdr_checksum;
    bit<32> src; bit<32> dst;
}
header udp_h { bit<16> src_port; bit<16> dst_port; bit<16> len; bit<16> checksum; }
header bth_h {
    bit<8>  opcode; bit<8> flags; bit<16> partition_key;
    bit<8>  reserved0; bit<24> qp;
    bit<1>  ack_request; bit<7> reserved1; bit<24> psn;
}

struct headers_t {
    ethernet_h eth; ipv4_h ip; udp_h udp; bth_h bth;
}

struct metadata_t {
    bit<32>  ctx;         /* compact context index from the CP table        */
    PortId_t out_port;    /* egress port from the context table             */
    bit<1>   hit;         /* context table hit marker                       */
    bit<32>  old_state;   /* expected PSN BEFORE this packet (sentinel)     */
    bit<24>  psn;         /* incoming BTH PSN, copied before the state step */
    bit<24>  delta;       /* RFC1982 psn - old_state (mod 2^24)             */
}

struct empty_metadata_t {}

/* Architecture port-metadata parser (resubmit aware), then the RC headers. */
parser TofinoIngressParser(packet_in pkt,
                           out ingress_intrinsic_metadata_t ig_intr) {
    state start {
        pkt.extract(ig_intr);
        transition select(ig_intr.resubmit_flag) {
            1 : parse_resubmit;
            0 : parse_port_metadata;
        }
    }
    state parse_resubmit { transition reject; }
    state parse_port_metadata {
        pkt.advance(PORT_METADATA_SIZE);
        transition accept;
    }
}

parser RcIngressParser(packet_in pkt, out headers_t hdr, out metadata_t meta,
                       out ingress_intrinsic_metadata_t ig_intr) {
    TofinoIngressParser() tofino_parser;
    state start {
        tofino_parser.apply(pkt, ig_intr);
        /* Define every out metadata on all parser-exit paths. */
        meta.ctx = 0;
        meta.out_port = 0;
        meta.hit = 1w0;
        meta.old_state = 32w0x7FFFFFFF;
        meta.psn = 24w0;
        meta.delta = 24w0;
        transition parse_eth;
    }
    state parse_eth {
        pkt.extract(hdr.eth);
        transition select(hdr.eth.ether_type) {
            ETHERTYPE_IPV4: parse_ip;
            default: reject;
        }
    }
    state parse_ip {
        pkt.extract(hdr.ip);
        transition select(hdr.ip.protocol) { IP_PROTO_UDP: parse_udp; default: reject; }
    }
    state parse_udp {
        pkt.extract(hdr.udp);
        transition select(hdr.udp.dst_port) {
            UDP_ROCE_PORT   : parse_bth;
            UDP_RCDATA_PORT : parse_bth;
            default: reject;
        }
    }
    state parse_bth { pkt.extract(hdr.bth); transition accept; }
}

control RcIngressDeparser(packet_out pkt, inout headers_t hdr, in metadata_t meta,
                          in ingress_intrinsic_metadata_for_deparser_t ig_dprsr) {
    apply {
        pkt.emit(hdr.eth);
        pkt.emit(hdr.ip);
        pkt.emit(hdr.udp);
        pkt.emit(hdr.bth);
    }
}

parser RcEgressParser(packet_in pkt, out headers_t hdr, out empty_metadata_t meta,
                      out egress_intrinsic_metadata_t eg_intr) {
    state start { transition accept; }
}

control RcEgress(inout headers_t hdr, inout empty_metadata_t meta,
                 in egress_intrinsic_metadata_t eg_intr,
                 in egress_intrinsic_metadata_from_parser_t eg_prsr,
                 inout egress_intrinsic_metadata_for_deparser_t eg_dprsr,
                 inout egress_intrinsic_metadata_for_output_port_t eg_oport) {
    apply { }
}

control RcEgressDeparser(packet_out pkt, inout headers_t hdr, in empty_metadata_t meta,
                         in egress_intrinsic_metadata_for_deparser_t eg_dprsr) {
    apply {
        pkt.emit(hdr.eth);
        pkt.emit(hdr.ip);
        pkt.emit(hdr.udp);
        pkt.emit(hdr.bth);
    }
}

control RcIngress(inout headers_t hdr, inout metadata_t meta,
                 in ingress_intrinsic_metadata_t ig_intr,
                 in ingress_intrinsic_metadata_from_parser_t ig_prsr,
                 inout ingress_intrinsic_metadata_for_deparser_t ig_dprsr,
                 inout ingress_intrinsic_metadata_for_tm_t ig_tm) {

    /* UNARMED sentinel, outside the low-24-bit expected-PSN range. */
    const bit<32> PSN_UNARMED = 32w0x7FFFFFFF;

    /* Next-expected PSN per context (low 24 bits); PSN_UNARMED sentinel. */
    Register<bit<32>, bit<32>>(CONTEXT_COUNT, PSN_UNARMED) psn_gate;

    /*
     * Atomic PSN-gate transition.  No subtraction and no memory slicing in the
     * stateful ALU: in-order is stored-expected == incoming PSN; nxt is psn+1
     * in 24 bits, so it wraps modulo 2^24 as RFC1982 requires.  Two compares
     * (unarmed sentinel, s == incoming) and one 24-bit add.
     */
    RegisterAction<bit<32>, bit<32>, bit<32>>(psn_gate) gate_action = {
        void apply(inout bit<32> s, out bit<32> old_state) {
            old_state = s;
            bit<32> incoming = (bit<32>) meta.psn;       /* zero-extended */
            bit<32> nxt = (bit<32>) (meta.psn + 24w1);   /* 24-bit add wraps */
            if ((s == PSN_UNARMED) || (s == incoming)) {
                s = nxt;
            }
        }
    };

    /* T2NA counter declaration carries the third (is_direct) argument. */
    Counter<bit<32>, bit<32>>(8, CounterType_t.PACKETS_AND_BYTES, false) gate_counters;

    action act_forward() {
        gate_counters.count(CNT_IN_ORDER);
        ig_tm.ucast_egress_port = meta.out_port;
        ig_tm.bypass_egress = 1w1;
    }
    /* T2NA drop_ctl is a 3-bit field; 0b111 = drop at deparser. */
    action act_drop_duplicate() { gate_counters.count(CNT_DUPLICATE);   ig_dprsr.drop_ctl = 3w1; }
    action act_drop_old()       { gate_counters.count(CNT_OLD_REORDER); ig_dprsr.drop_ctl = 3w1; }
    action act_drop_gap()       { gate_counters.count(CNT_FUTURE_GAP);  ig_dprsr.drop_ctl = 3w1; }
    action act_ctx_miss()       { gate_counters.count(CNT_CTX_MISS);    ig_dprsr.drop_ctl = 3w1; }

    /* Stage 1: full-key classification + one atomic gate step. */
    action rc_lookup(bit<32> idx, PortId_t out_port) {
        meta.ctx = idx;
        meta.out_port = out_port;
        meta.old_state = gate_action.execute(idx);  /* low 24 bits or sentinel */
        meta.hit = 1w1;
    }
    action rc_miss() {
        meta.hit = 1w0;
        meta.old_state = 32w0x7FFFFFFF;
    }
    table rc_context {
        key = {
            ig_intr.ingress_port : exact;
            hdr.ip.src           : exact;
            hdr.ip.dst           : exact;
            hdr.bth.qp           : exact;
        }
        actions = { rc_lookup; rc_miss; }
        size = CONTEXT_COUNT;
        default_action = rc_miss();
    }

    /*
     * Stage 2 barrier + one plain subtraction.  The RegisterAction result
     * rides the action-data bus during stage 1 and cannot be an arithmetic
     * operand there; after this keyless table it is ordinary metadata.
     */
    action act_compute_delta() {
        /* Metadata (not ALU memory) cast to 24 bits wraps modulo 2^24. */
        meta.delta = meta.psn - (bit<24>) meta.old_state;
    }
    table gate_delta {
        actions = { act_compute_delta; }
        default_action = act_compute_delta();
        size = 1;
    }

    /*
     * Stage 3: const ternary verdict policy, masks only.  Priority order:
     *   1. lookup miss (hit == 0)
     *   2. first packet for a context (old_state == UNARMED sentinel)
     *   3. armed, delta == 0          -> in-order / consecutive
     *   4. armed, delta == 2^24-1     -> duplicate (last accepted PSN)
     *   5. armed, delta[23] == 0, !=0 -> forward half-space gap
     *   default delta[23] == 1        -> RFC1982 "past" / old reorder
     */
    table verdict_policy {
        key = {
            meta.hit       : ternary;
            meta.old_state : ternary;
            meta.delta     : ternary;
        }
        actions = { act_forward; act_drop_duplicate; act_drop_old; act_drop_gap; act_ctx_miss; }
        const entries = {
            (1w0 &&& 1w1, 32w0x00000000 &&& 32w0x00000000, 24w0x000000 &&& 24w0x000000) : act_ctx_miss();
            (1w1 &&& 1w1, 32w0x7FFFFFFF &&& 32w0xFFFFFFFF, 24w0x000000 &&& 24w0x000000) : act_forward();
            (1w1 &&& 1w1, 32w0x00000000 &&& 32w0x00000000, 24w0x000000 &&& 24w0xFFFFFF) : act_forward();
            (1w1 &&& 1w1, 32w0x00000000 &&& 32w0x00000000, 24w0xFFFFFF &&& 24w0xFFFFFF) : act_drop_duplicate();
            (1w1 &&& 1w1, 32w0x00000000 &&& 32w0x00000000, 24w0x000000 &&& 24w0x800000) : act_drop_gap();
        }
        size = 16;
        default_action = act_drop_old();
    }

    apply {
        meta.ctx = 0;
        meta.out_port = 0;
        meta.hit = 1w0;
        meta.old_state = 32w0x7FFFFFFF;
        meta.delta = 24w0;
        meta.psn = hdr.bth.psn;   /* copy to metadata before the stateful step */

        rc_context.apply();
        gate_delta.apply();
        verdict_policy.apply();
    }
}

Pipeline(RcIngressParser(), RcIngress(), RcIngressDeparser(),
         RcEgressParser(), RcEgress(), RcEgressDeparser()) pipe;
Switch(pipe) main;
