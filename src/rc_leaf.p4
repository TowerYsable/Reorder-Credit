/*
 * Reorder-Credit full leaf data plane, native Intel Tofino2/T2NA, BF-SDE 9.7.0.
 *
 * Lab build command for BF-SDE 9.7.0 with a T2NA-capable bf-p4c.  A source
 * revision that changes stateful tables must be recompiled there; host tests
 * in this repository are not a substitute for BF-SDE/Tofino2 compilation:
 *   bf-p4c --target tofino2 --arch t2na --std p4-16 \
 *          -DCONTEXT_COUNT=4096 -DLEDGER_COUNT=64 -DPOOL_COUNT=64 \
 *          -DPOOL_FIFOS=64 src/rc_leaf.p4
 *
 * SALU-feasibility pattern (T2NA: <=4 compares per RegisterAction, simple
 * expressions only, no metadata writes inside a RegisterAction):
 *   stateless stages compute a small per-register OP code and precomputed
 *   operand words from parser fields and earlier register return values;
 *   each stateful table is keyed on its OP and dispatches to one-purpose
 *   RegisterActions, each performing a single transition with at most one
 *   whole-word compare and one add/sub or one constant/metadata write.
 *
 * One program is loaded on every leaf; t_role makes a block SOURCE/DST.
 *
 * Source: Gatekeeper one-boundary-per-QP FSM (gk_reg), packet hold beyond b,
 *   16-byte RC_DATA insertion (TAIL u old path, REROUTED successors new path,
 *   END only at b).
 * Destination: monotonic grant allocator; the dual-ledger arbiter in one
 *   atomic 64-bit resource word (state, queue tokens, holding credits,
 *   physical FIFO pool, grant); stateless stages precompute expected/new and
 *   the stateful stage performs one whole-word CAS; per-context owner CAS;
 *   immutable boundary u/b; ordered PSN cursor; reserved-FIFO occupancy;
 *   recirculated ingress-TM drain-marker fence; RC_DATA removal with
 *   length/checksum fixup to the unmodified RNIC.
 *
 * The P4 owns every state transition/enqueue-release/fence decision. Packet
 * bytes use the CP-configured TM mirror/recirc ports; GRANT/ACK/CLEAR wire
 * responses are emitted by the on-switch CPU agent after a trap.
 */
#include <t2na.p4>

#ifndef CONTEXT_COUNT
#define CONTEXT_COUNT 4096
#endif
#ifndef LEDGER_COUNT
#define LEDGER_COUNT 64
#endif
#ifndef POOL_COUNT
#define POOL_COUNT 64
#endif
#ifndef POOL_FIFOS
#define POOL_FIFOS POOL_COUNT
#endif
#ifndef QMAX
#define QMAX 16
#endif
#ifndef HMAX
#define HMAX 240
#endif
#ifndef KMAX_SPAN
#define KMAX_SPAN 2048
#endif

const bit<16> ETHERTYPE_IPV4 = 16w0x0800;
const bit<16> ETHERTYPE_MARK = 16w0x88B5;
const bit<8>  IP_PROTO_UDP   = 8w17;
const bit<16> UDP_ROCE_PORT = 16w4791;
const bit<16> UDP_RCDATA    = 16w4793;
const bit<16> UDP_CTRL      = 16w4794;
const bit<32> UNSET32       = 32w0x7FFFFFFF;
const bit<24> UNSET24       = 24w0x7FFFFF;
/* T2NA Register elements cannot be 24 bits; keep PSN state in hi byte + low halfword. */
const bit<8>  UNSET_PSN_HI  = 8w0x7F;
const bit<16> UNSET_PSN_LO  = 16w0xFFFF;
const bit<32> UNSET_PSN_WORD = 32w0x00FFFFFF;

const bit<8> OP_TAIL     = 8w1;
const bit<8> OP_REROUTED = 8w2;

const bit<8> CTRL_REQUEST       = 8w1;
const bit<8> CTRL_GRANT         = 8w2;
const bit<8> CTRL_SPEND_CLAIM   = 8w3;
const bit<8> CTRL_SPEND_ACK     = 8w4;
const bit<8> CTRL_SPEND_NACK    = 8w5;
const bit<8> CTRL_RETURN_UNUSED = 8w6;
const bit<8> CTRL_CLEAR         = 8w8;
const bit<8> CTRL_CLEAR_ACK     = 8w9;
const bit<8> CTRL_CLEAR_DONE    = 8w10;

const bit<8> ROLE_NONE = 8w0;
const bit<8> ROLE_SRC  = 8w1;
const bit<8> ROLE_DST  = 8w2;

/* Gatekeeper phases. */
const bit<8> GK_IDLE          = 8w0;
const bit<8> GK_REQ_PENDING   = 8w1;
const bit<8> GK_GRANTED       = 8w2;
const bit<8> GK_CLAIM_PENDING = 8w3;
const bit<8> GK_ACTIVE        = 8w4;
const bit<8> GK_CLOSE_PENDING = 8w5;
const bit<8> GK_WAIT_DONE     = 8w6;

/* Ledger / owner states. */
const bit<8> ST_FREE    = 8w0;
const bit<8> ST_GRANTED = 8w1;   /* G */
const bit<8> ST_CLAIMED = 8w2;   /* I */
const bit<8> ST_PREOPEN = 8w3;   /* R, gate not yet opened */
const bit<8> ST_OPEN    = 8w4;   /* R, gate open */

const bit<8> FENCE_IDLE  = 8w0;
const bit<8> FENCE_ARMED = 8w1;
const bit<8> FENCE_DRAIN = 8w2;

/* Event / counter slots (slot 31 counts every packet reaching dispatch). */
const bit<32> EV_NONE          = 32w31;
const bit<32> EV_IN_ORDER      = 32w0;
const bit<32> EV_DUP           = 32w1;
const bit<32> EV_OLD           = 32w2;
const bit<32> EV_GAP           = 32w3;
const bit<32> EV_CTX_MISS      = 32w4;
const bit<32> EV_TAG_REJECT    = 32w5;
const bit<32> EV_GK_HOLD       = 32w6;
const bit<32> EV_BYPASS        = 32w7;
const bit<32> EV_GRANT_ALLOC   = 32w8;
const bit<32> EV_GRANT_DENY    = 32w9;
const bit<32> EV_CLAIM_OK      = 32w10;
const bit<32> EV_NACK          = 32w11;
const bit<32> EV_BIND          = 32w12;
const bit<32> EV_FIFO_ENQ      = 32w13;
const bit<32> EV_FIFO_REL      = 32w14;
const bit<32> EV_FENCE_FIRST   = 32w15;
const bit<32> EV_FENCE_DRAINED = 32w16;
const bit<32> EV_FENCE_RETRY   = 32w17;
const bit<32> EV_DETACH        = 32w18;
const bit<32> EV_RETIRE        = 32w19;
const bit<32> EV_RETURN_UNUSED = 32w20;
const bit<32> EV_CTRL_CPU      = 32w21;
const bit<32> EV_TOMB_REPLAY   = 32w22;
const bit<32> EV_GK_EVT        = 32w23;
const bit<32> EV_STRIP         = 32w24;
const bit<32> EV_POOL_DENY     = 32w25;
const bit<32> EV_MARKER_BAD    = 32w26;
const bit<32> EV_TAIL_OPEN     = 32w27;
const bit<32> EV_CLAIM_REJECT  = 32w28;
const bit<32> EV_GK_DROP       = 32w29;
const bit<32> EV_ENCAP         = 32w30;
const bit<32> CNT_SLOTS        = 32w32;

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
header rc_data_h {
    bit<4>  version; bit<4> opcode; bit<8> eflags;
    bit<24> boundary_psn; bit<8> old_path; bit<8> new_path;
    bit<16> committed_cost; bit<16> epoch; bit<24> nonce;
    bit<16> reserved;
}
header rc_control_h {
    bit<8> version; bit<8> subtype; bit<16> destination;
    bit<8> traffic_class; bit<8> reserved0; bit<16> source;
    bit<24> qp; bit<24> grant; bit<24> boundary_start; bit<24> boundary_end;
    bit<8> old_path; bit<8> new_path; bit<16> committed_cost;
    bit<16> queue_tokens; bit<16> holding_credits; bit<16> reserved1;
}
header rc_marker_h { bit<32> magic; bit<32> ctx; }

struct headers_t {
    ethernet_h   eth;
    ipv4_h       ip;
    udp_h        udp;
    rc_data_h    rc_data;
    rc_control_h rc_control;
    rc_marker_h  marker;
    bth_h        bth;
}

struct metadata_t {
    bit<8>  role;
    bit<16> switch_id;
    bit<1>  is_control;
    bit<1>  is_rcdata;
    bit<1>  is_marker;
    bit<1>  from_cpu;
    bit<1>  from_fifo;
    bit<1>  hit;
    bit<32> ctx;
    bit<32> ledger_idx;

    /* Parsed header fields.  BTH PSN is read directly from its header PHV. */
    bit<8>  subtype;
    bit<8>  opcode;
    bit<1>  end_flag;
    bit<24> grant;

    /* CP policy and ports. */
    bit<8>  q_cfg;
    bit<16> h_cfg;
    bit<8>  q_req;
    bit<16> h_req;
    bit<8>  ctrl_old_path;
    bit<8>  ctrl_new_path;
    bit<16> ctrl_cost;
    bit<8>  cfg_old_path;
    bit<8>  cfg_new_path;
    bit<16> cfg_cost;
    bit<24> ctrl_u;
    bit<24> ctrl_b;
    PortId_t old_port;
    PortId_t new_port;
    PortId_t rnic_port;
    PortId_t cpu_port;
    PortId_t recirc_port;
    PortId_t peer_port;
    PortId_t hold_port;
    PortId_t fifo_port;

    /* Narrow predicates and packet class. One 24-bit scratch is reused by
     * non-overlapping arithmetic barriers to avoid rotational PHV clusters. */
    bit<1>  req_valid;
    bit<1>  pool_ok;
    bit<1>  q_full;
    bit<1>  h_full;
    bit<1>  grant_eq;
    bit<1>  span_ok;
    bit<1>  bundle_eq;
    bit<1>  path_ok;
    bit<1>  cap_ok;
    bit<1>  context_ok;
    bit<1>  fence_ready;
    bit<1>  occ_zero;
    bit<1>  boundary_ok;
    bit<1>  clear_ready;
    bit<1>  is_tail;
    bit<1>  is_succ;
    bit<1>  delta_zero;
    bit<1>  delta_dup;
    bit<1>  delta_sign;
    bit<1>  left_zero;
    bit<1>  left_sign;
    bit<1>  tag_d_zero;
    bit<1>  tag_d_sign;
    bit<1>  tag_l_sign;
    bit<24> span_d;
    bit<8>  tag_du_hi;
    bit<16> tag_du_lo;
    bit<8>  tag_dl_hi;
    bit<16> tag_dl_lo;
    bit<1>  marker_kick;
    bit<1>  marker_post;
    bit<8>  scratch_hi;
    bit<16> scratch_lo;
    bit<8>  psn_inc_carry;
    bit<8>  src_u_hi;
    bit<16> src_u_lo;
    bit<8>  src_b_hi;
    bit<16> src_b_lo;
    bit<1>  boundaries_valid;
    bit<1>  alloc_hi;
    bit<1>  alloc_lo;
    bit<1>  alloc_eq;
    bit<8>  cur_cls;
    bit<8>  src_cls;
    bit<8>  owner_state;
    bit<8>  old_owner_state;
    bit<8>  old_cur_state;

    bit<1>  grant_en;
    bit<8>  l_op;

    /* Precomputed CAS operands, split into legal SALU widths. */
    bit<8>  q_new;
    bit<16> h_expected;
    bit<16> h_new;
    bit<8>  pool_expected;
    bit<8>  pool_new;
    bit<8>  old_pool;
    bit<8>  old_q;
    bit<8>  old_h;
    bit<32> owner_expected;
    bit<32> owner_new;
    bit<32> boundary_hi_word;
    bit<32> boundary_lo_word;
    bit<32> rv_boundary_hi;
    bit<32> rv_boundary_lo;
    bit<1>  boundary_arm;
    bit<1>  owner_written;
    bit<1>  owner_attempt;
    bit<8>  owner_code;
    bit<32> gk_expected;
    bit<32> gk_new;
    bit<8>  cur_state_expected;
    bit<8>  cur_state_new;
    bit<8>  cur_psn_expected_hi;
    bit<16> cur_psn_expected_lo;
    bit<8>  cur_psn_new_hi;
    bit<16> cur_psn_new_lo;
    bit<32> cur_expected_word;
    bit<32> cur_new_word;
    bit<32> cur_preopen_word;
    bit<32> cur_open_pkt_word;
    bit<8>  fence_expected;
    bit<8>  fence_new;
    bit<8>  occ_expected;
    bit<8>  occ_new;
    bit<16> foc_expected;
    bit<32> foc_new;
    bit<1>  fence_write;
    bit<1>  occ_write;
    bit<1>  occ_cap;
    bit<1>  occ_present;

    /* Register result buses, split into byte/halfword SALU containers. */
    bit<32> rv_grant;
    bit<32> rv_ledger;
    bit<8>  rv_bu_hi;
    bit<16> rv_bu_lo;
    bit<8>  rv_bb_hi;
    bit<16> rv_bb_lo;
    bit<8>  data_bu_hi;
    bit<16> data_bu_lo;
    bit<24> rv_bu24;
    bit<24> rv_bb24;
    bit<32> ledger_expected;
    bit<32> ledger_new;
    bit<32> ledger_claim_new;
    bit<32> ledger_refund_new;
    bit<32> rv_owner;
    bit<32> rv_gk;
    bit<8>  rv_cur_state;
    bit<8>  rv_cur_psn_hi;
    bit<16> rv_cur_psn_lo;
    bit<24> rv_cur24;
    bit<32> rc_nonce_hi_word;
    bit<8>  rv_fence;
    bit<8>  rv_occ;

    /* Marker-only result buses.  Keep them disjoint from the ordinary RC_DATA
     * metadata so an exit()-taken marker branch cannot create next-table
     * anti-dependencies into the long Gatekeeper/PSN placement chain. */
    bit<8>  marker_rv_occ;
    bit<8>  marker_rv_fence;
    bit<1>  marker_fence_write;

    /* Final dispatch. */
    bit<32> event;
    bit<6>  verdict;
    PortId_t out_port;
}

struct empty_metadata_t {}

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

parser RcIngressParser(packet_in pkt, out headers_t hdr, out metadata_t m,
                       out ingress_intrinsic_metadata_t ig_intr) {
    TofinoIngressParser() tofino_parser;

    state start {
        tofino_parser.apply(pkt, ig_intr);

        m.role = ROLE_NONE; m.switch_id = 16w0;
        m.is_control = 1w0; m.is_rcdata = 1w0; m.is_marker = 1w0;
        m.from_cpu = 1w0; m.from_fifo = 1w0; m.hit = 1w0;
        m.ctx = 32w0; m.ledger_idx = 32w0;

        m.subtype = 8w0; m.opcode = 8w0; m.end_flag = 1w0;
        m.grant = 24w0;

        m.q_cfg = 8w1; m.h_cfg = 16w0;
        m.q_req = 8w0; m.h_req = 16w0;
        m.ctrl_old_path = 8w0; m.ctrl_new_path = 8w0;
        m.cfg_old_path = 8w1; m.cfg_new_path = 8w2;
        m.ctrl_cost = 16w0; m.cfg_cost = 16w7;
        m.ctrl_u = 24w0; m.ctrl_b = 24w0;
                m.old_port = 0; m.new_port = 0; m.rnic_port = 0;
        m.cpu_port = 0; m.recirc_port = 0; m.peer_port = 0;
        m.hold_port = 0; m.fifo_port = 0;

        m.req_valid = 1w0; m.span_ok = 1w0;
        m.q_full = 1w0; m.h_full = 1w0;
        m.bundle_eq = 1w0; m.path_ok = 1w0;
        m.cap_ok = 1w0;
        m.context_ok = 1w0; m.fence_ready = 1w0;
        m.occ_zero = 1w0; m.boundary_ok = 1w0; m.clear_ready = 1w0;
        m.is_tail = 1w0; m.is_succ = 1w0;
        m.delta_zero = 1w1; m.delta_dup = 1w0; m.delta_sign = 1w0;
        m.left_zero = 1w1; m.left_sign = 1w0;
        m.tag_d_zero = 1w1; m.tag_d_sign = 1w0; m.tag_l_sign = 1w0;
        m.span_d = 24w0;
        m.tag_du_hi = 8w0; m.tag_du_lo = 16w0;
        m.tag_dl_hi = 8w0; m.tag_dl_lo = 16w0;
        m.marker_kick = 1w0; m.marker_post = 1w0;
        m.scratch_hi = 8w0; m.scratch_lo = 16w0;
        m.psn_inc_carry = 8w0;
        m.src_u_hi = 8w0; m.src_u_lo = 16w0;
        m.src_b_hi = 8w0; m.src_b_lo = 16w0;
        m.data_bu_hi = 8w0; m.data_bu_lo = 16w0;
        m.boundaries_valid = 1w0;
        m.alloc_hi = 1w0; m.alloc_lo = 1w0;
        m.alloc_eq = 1w0;
        m.cur_cls = 8w0; m.src_cls = 8w0;
        m.owner_state = ST_FREE; m.old_owner_state = ST_FREE;
        m.old_cur_state = ST_FREE;

        m.grant_en = 1w0;
        m.l_op = 8w0;

        m.q_new = 8w0;
        m.h_expected = 16w0; m.h_new = 16w0;
        m.pool_expected = 8w0; m.pool_new = 8w0;
        m.old_pool = 8w0; m.old_q = 8w0; m.old_h = 8w0;
        m.owner_expected = 32w0;
        m.owner_new = 32w0; m.owner_written = 1w0;
        m.ledger_expected = 32w0;
        m.ledger_new = 32w0;
        m.ledger_claim_new = 32w0;
        m.ledger_refund_new = 32w0;
        m.boundary_hi_word = 32w0;
        m.boundary_lo_word = 32w0;
        m.rv_boundary_hi = 32w0;
        m.rv_boundary_lo = 32w0;
        m.boundary_arm = 1w0;
        m.gk_expected = 32w0; m.gk_new = 32w0;
        m.cur_state_expected = ST_FREE; m.cur_state_new = ST_FREE;
        m.cur_psn_expected_hi = UNSET_PSN_HI;
        m.cur_psn_expected_lo = UNSET_PSN_LO;
        m.cur_psn_new_hi = UNSET_PSN_HI;
        m.cur_psn_new_lo = UNSET_PSN_LO;
        m.cur_expected_word = 32w0x00FFFFFF;
        m.cur_new_word = 32w0x00FFFFFF;
        m.fence_expected = FENCE_IDLE; m.fence_new = FENCE_IDLE;
        m.occ_expected = 8w0; m.occ_new = 8w0;
        m.foc_expected = 16w0; m.foc_new = 32w0;
        m.fence_write = 1w0; m.occ_write = 1w0;
        m.occ_cap = 1w0; m.occ_present = 1w0;

        m.rv_grant = 32w0;
        m.rv_ledger = 32w0;
        m.rv_bu_hi = UNSET_PSN_HI; m.rv_bu_lo = UNSET_PSN_LO;
        m.rv_bb_hi = UNSET_PSN_HI; m.rv_bb_lo = UNSET_PSN_LO;
        m.owner_new = 32w0; m.ledger_new = 32w0; m.rv_ledger = 32w0;
        m.rv_owner = 32w0; m.rv_gk = 32w0;
        m.rv_cur_state = ST_FREE;
        m.rv_cur_psn_hi = UNSET_PSN_HI; m.rv_cur_psn_lo = UNSET_PSN_LO;
        m.rv_fence = FENCE_IDLE; m.rv_occ = 8w0;
        m.marker_rv_occ = 8w0;
        m.marker_rv_fence = FENCE_IDLE;
        m.marker_fence_write = 1w0;

        m.event = EV_NONE; m.verdict = 6w1; m.out_port = 0;
        transition parse_eth;
    }

    state parse_eth {
        pkt.extract(hdr.eth);
        transition select(hdr.eth.ether_type) {
            ETHERTYPE_IPV4 : parse_ip;
            ETHERTYPE_MARK : parse_marker;
            default        : reject;
        }
    }
    state parse_marker {
        pkt.extract(hdr.marker);
        transition accept;
    }
    state parse_ip {
        pkt.extract(hdr.ip);
        transition select(hdr.ip.protocol) {
            IP_PROTO_UDP : parse_udp;
            default      : reject;
        }
    }
    state parse_udp {
        pkt.extract(hdr.udp);
        transition select(hdr.udp.dst_port) {
            UDP_ROCE_PORT : parse_bth;
            UDP_RCDATA    : parse_rc_data;
            UDP_CTRL      : parse_rc_control;
            default       : reject;
        }
    }
    state parse_rc_data {
        pkt.extract(hdr.rc_data);
        transition parse_bth;
    }
    state parse_rc_control {
        pkt.extract(hdr.rc_control);
        transition accept;
    }
    state parse_bth {
        pkt.extract(hdr.bth);
        transition accept;
    }
}

control RcIngressDeparser(packet_out pkt, inout headers_t hdr, in metadata_t m,
                          in ingress_intrinsic_metadata_for_deparser_t ig_dprsr) {
    Checksum() ipv4_csum;
    apply {
        if (hdr.ip.isValid()) {
            hdr.ip.hdr_checksum = ipv4_csum.update({
                hdr.ip.version, hdr.ip.ihl, hdr.ip.diffserv, hdr.ip.total_len,
                hdr.ip.identification, hdr.ip.flags, hdr.ip.frag_offset,
                hdr.ip.ttl, hdr.ip.protocol, hdr.ip.src, hdr.ip.dst
            });
        }
        pkt.emit(hdr.eth);
        pkt.emit(hdr.marker);
        pkt.emit(hdr.ip);
        pkt.emit(hdr.udp);
        pkt.emit(hdr.rc_control);
        pkt.emit(hdr.rc_data);
        pkt.emit(hdr.bth);
    }
}

parser RcEgressParser(packet_in pkt, out headers_t hdr, out empty_metadata_t m,
                      out egress_intrinsic_metadata_t eg_intr) {
    state start { transition accept; }
}

control RcEgress(inout headers_t hdr, inout empty_metadata_t m,
                 in egress_intrinsic_metadata_t eg_intr,
                 in egress_intrinsic_metadata_from_parser_t eg_prsr,
                 inout egress_intrinsic_metadata_for_deparser_t eg_dprsr,
                 inout egress_intrinsic_metadata_for_output_port_t eg_oport) {
    apply { }
}

control RcEgressDeparser(packet_out pkt, inout headers_t hdr, in empty_metadata_t m,
                         in egress_intrinsic_metadata_for_deparser_t eg_dprsr) {
    Checksum() ipv4_csum;
    apply {
        if (hdr.ip.isValid()) {
            hdr.ip.hdr_checksum = ipv4_csum.update({
                hdr.ip.version, hdr.ip.ihl, hdr.ip.diffserv, hdr.ip.total_len,
                hdr.ip.identification, hdr.ip.flags, hdr.ip.frag_offset,
                hdr.ip.ttl, hdr.ip.protocol, hdr.ip.src, hdr.ip.dst
            });
        }
        pkt.emit(hdr.eth);
        pkt.emit(hdr.marker);
        pkt.emit(hdr.ip);
        pkt.emit(hdr.udp);
        pkt.emit(hdr.rc_control);
        pkt.emit(hdr.rc_data);
        pkt.emit(hdr.bth);
    }
}

control RcIngress(inout headers_t hdr, inout metadata_t m,
                  in ingress_intrinsic_metadata_t ig_intr,
                  in ingress_intrinsic_metadata_from_parser_t ig_prsr,
                  inout ingress_intrinsic_metadata_for_deparser_t ig_dprsr,
                  inout ingress_intrinsic_metadata_for_tm_t ig_tm) {

    Counter<bit<32>, bit<32>>(CNT_SLOTS, CounterType_t.PACKETS_AND_BYTES, false)
        rc_counters;
    /* Drain markers exit through a short independent graph and therefore need
     * a separate stats attachment; a shared counter with t_commit is not
     * provably mutually exclusive to BF-SDE 9.7. */
    Counter<bit<32>, bit<32>>(CNT_SLOTS, CounterType_t.PACKETS_AND_BYTES, false)
        rc_marker_counters;
    Counter<bit<32>, bit<32>>(CNT_SLOTS, CounterType_t.PACKETS_AND_BYTES, false)
        rc_data_counters;
    Counter<bit<32>, bit<32>>(CNT_SLOTS, CounterType_t.PACKETS_AND_BYTES, false)
        rc_src_counters;
    /* Count configured-port packets at the first port-classification table.
     * Keeping this stats attachment out of the late commit stage avoids a
     * second counter attachment beside header rewrite and event counters. */
    Counter<bit<32>, bit<32>>(1, CounterType_t.PACKETS_AND_BYTES, false)
        rc_total_counters;

    Register<bit<32>, bit<32>>(1, 0) grant_alloc_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(grant_alloc_reg) grant_inc_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            s = s + 32w1;
            rv = s;
        }
    };

    /* Owner record: [31:24]=state, [23:0]=grant.
     * BF-SDE 9.7 crashes when a 32-bit owner RA combines state compare, grant
     * compare and arithmetic/CAS.  The pipeline therefore uses:
     *   t_owner_peek   : one read-only RA, publishes old state/grant;
     *   t_owner_commit : TCAM-authorized, one unconditional simple RA. */
    Register<bit<32>, bit<32>>(CONTEXT_COUNT, 0) owner_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(owner_reg) owner_peek_ra = {
        void apply(inout bit<32> s, out bit<32> r) { r = s; }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(owner_reg) owner_set_ra = {
        void apply(inout bit<32> s, out bit<32> r) {
            r = s;
            if (s == m.owner_expected) { s = m.owner_new; }
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(owner_reg) owner_clear_ra = {
        void apply(inout bit<32> s, out bit<32> r) {
            r = s;
            if (s == m.owner_expected) { s = 32w0; }
        }
    };

    /* Dual-ledger resource word: [27:21]=pool, [20:13]=q, [12:5]=h,
     * [4:0]=transition code.  Keep it as one whole PHV word; do not unpack
     * q/h/pool into slices across stages.  Pool-full is a masked whole-word
     * TCAM test of bit 27. */
    Register<bit<32>, bit<32>>(LEDGER_COUNT, 0) ledger_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(ledger_reg) ledger_peek_ra = {
        void apply(inout bit<32> s, out bit<32> r) { r = s; }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(ledger_reg) ledger_set_ra = {
        void apply(inout bit<32> s, out bit<32> r) {
            r = s;
            if (s == m.ledger_expected) { s = m.ledger_new; }
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(ledger_reg) ledger_claim_add_ra = {
        void apply(inout bit<32> s, out bit<32> r) {
            /* Candidate is precomputed from the old aggregate.  The one
             * whole-word compare makes concurrent/old updates fail closed. */
            r = s;
            if (s == m.ledger_expected) { s = m.ledger_new; }
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(ledger_reg) ledger_clear_ra = {
        void apply(inout bit<32> s, out bit<32> r) {
            /* Decrement only this owner's bundle and one FIFO handle; other
             * owners sharing the same (destination, class) ledger survive. */
            r = s;
            if (s == m.ledger_expected) { s = m.ledger_new; }
        }
    };

    Register<bit<32>, bit<32>>(CONTEXT_COUNT, 0) gk_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(gk_reg) gk_peek_ra = {
        void apply(inout bit<32> s, out bit<32> rv) { rv = s; }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(gk_reg) gk_cas_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if (s == m.gk_expected) { s = m.gk_new; }
        }
    };

    /* Immutable boundary pair split into legal 32-bit SALU words:
     * high = [valid(1), reserved(7), U(24)], low = [reserved(8), B(24)].
     * Clear invalidates high before touching low.  Claim writes low first
     * and publishes the valid high word only after the B half is present. */
    Register<bit<32>, bit<32>>(CONTEXT_COUNT, 0) boundary_hi_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(boundary_hi_reg) boundary_hi_peek_clr_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if (m.clear_ready == 1w1) { s = 32w0; }
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(boundary_hi_reg) boundary_hi_commit_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if ((s == 32w0) && (m.boundary_arm == 1w1)) {
                s = m.boundary_hi_word;
            }
        }
    };

    Register<bit<32>, bit<32>>(CONTEXT_COUNT, 0) boundary_lo_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(boundary_lo_reg) boundary_lo_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if (m.boundary_arm == 1w1) { s = m.boundary_lo_word; }
            if (m.clear_ready == 1w1) { s = 32w0; }
        }
    };

    /* Packed atomic cursor word:
     * [31:24]=phase, [23:16]=expected PSN high, [15:0]=expected PSN low.
     * The earlier split form needed three peeks and three CAS tables on the
     * destination critical path; this form uses one read and one atomic CAS. */
    Register<bit<32>, bit<32>>(CONTEXT_COUNT, 32w0x00FFFFFF) cursor_reg;
    RegisterAction<bit<32>, bit<32>, bit<32>>(cursor_reg) cur_clear_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            s = 32w0x00FFFFFF;
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(cursor_reg) cur_arm_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            s = (bit<32>) (ST_CLAIMED ++ UNSET_PSN_HI ++ UNSET_PSN_LO);
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(cursor_reg) cur_tail_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if (s == m.cur_expected_word) { s = m.cur_new_word; }
            if (s == m.cur_preopen_word) { s = m.cur_new_word; }
        }
    };
    RegisterAction<bit<32>, bit<32>, bit<32>>(cursor_reg) cur_succ_ra = {
        void apply(inout bit<32> s, out bit<32> rv) {
            rv = s;
            if (s == m.cur_expected_word) {
                s = m.cur_preopen_word;
            } else if (s == m.cur_open_pkt_word) {
                s = m.cur_new_word;
            }
        }
    };

    /* Separate legal-width fence and FIFO-occupancy registers.
     *
     * BF-SDE 9.7.0 hits a stateful-instruction bounds bug for negative
     * updates packed into a 16/32-bit FOC word.  An 8-bit occupancy register
     * can represent decrement as local wrap-around add 255.  The fence word
     * is independent and only advances IDLE->ARMED->DRAIN or clears to zero.
     * Marker packets read occupancy first and execute the fence transition in
     * a second stateful table only when occupancy is zero. */
    Register<bit<8>, bit<32>>(CONTEXT_COUNT, FENCE_IDLE) fence_reg;
    RegisterAction<bit<8>, bit<32>, bit<8>>(fence_reg) fence_peek_ra = {
        void apply(inout bit<8> s, out bit<8> rv) { rv = s; }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(fence_reg) fence_arm_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            if (s == FENCE_IDLE) { s = FENCE_ARMED; }
        }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(fence_reg) fence_drain_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            if (s == FENCE_ARMED) { s = FENCE_DRAIN; }
        }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(fence_reg) fence_clear_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            if (s == FENCE_DRAIN) { s = FENCE_IDLE; }
        }
    };

    Register<bit<8>, bit<32>>(CONTEXT_COUNT, 0) occ_reg;
    RegisterAction<bit<8>, bit<32>, bit<8>>(occ_reg) occ_peek_ra = {
        void apply(inout bit<8> s, out bit<8> rv) { rv = s; }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(occ_reg) occ_inc_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            if (s != (bit<8>) POOL_FIFOS) { s = s + 8w1; }
        }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(occ_reg) occ_dec_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            if (s != 8w0) { s = s + 8w255; }
        }
    };
    RegisterAction<bit<8>, bit<32>, bit<8>>(occ_reg) occ_clear_ra = {
        void apply(inout bit<8> s, out bit<8> rv) {
            rv = s;
            s = 8w0;
        }
    };

    /* ----------------------------- CP / stateless tables ----------------------------- */

    action a_role(bit<8> role, bit<16> switch_id,
                  PortId_t cpu_port, PortId_t recirc_port) {
        rc_total_counters.count(32w0);
        m.role = role;
        m.switch_id = switch_id;
        m.cpu_port = cpu_port;
        m.recirc_port = recirc_port;
    }
    table t_role {
        key = { ig_intr.ingress_port : exact; }
        actions = { a_role; }
        size = 288;
    }

    /* Packet-field extraction is in the control apply block on purpose:
     * T2NA action RAM may only branch on simple action-data parameters. */
    action a_ctx(bit<32> ctx, bit<32> ledger_idx, bit<8> q_cfg, bit<16> h_cfg) {
        m.hit = 1w1;
        m.ctx = ctx;
        m.ledger_idx = ledger_idx;
        m.q_cfg = q_cfg;
        m.h_cfg = h_cfg;
    }
    action a_ctx_miss() {
        /* Fail closed without attaching a counter to the context lookup
         * itself; t_context_ctrl and late control classifiers must not share
         * a non-mutually-exclusive stats attachment. */
        m.hit = 1w0;
        m.event = EV_CTX_MISS;
        ig_dprsr.drop_ctl = 3w1;
    }
    table t_context_ctrl {
        key = { ig_intr.ingress_port : exact; hdr.ip.src : exact;
                hdr.ip.dst : exact; hdr.rc_control.qp : exact; }
        actions = { a_ctx; a_ctx_miss; }
        size = CONTEXT_COUNT;
        default_action = a_ctx_miss();
    }
    table t_context_data {
        key = { ig_intr.ingress_port : exact; hdr.ip.src : exact;
                hdr.ip.dst : exact; hdr.bth.qp : exact; }
        actions = { a_ctx; a_ctx_miss; }
        size = CONTEXT_COUNT;
        default_action = a_ctx_miss();
    }

    action a_paths(PortId_t old_port, PortId_t new_port, PortId_t rnic_port,
                   PortId_t peer_port, PortId_t hold_port, PortId_t fifo_port,
                   bit<8> expected_old_path, bit<8> expected_new_path,
                   bit<16> expected_cost) {
        m.old_port = old_port; m.new_port = new_port;
        m.rnic_port = rnic_port; m.peer_port = peer_port;
        m.hold_port = hold_port; m.fifo_port = fifo_port;
        m.cfg_old_path = expected_old_path;
        m.cfg_new_path = expected_new_path;
        m.cfg_cost = expected_cost;
    }
    action a_paths_miss() { m.hit = 1w0; }
    table t_paths {
        key = { m.ctx : exact; }
        actions = { a_paths; a_paths_miss; }
        size = CONTEXT_COUNT;
        default_action = a_paths_miss();
    }

    /* CLAIM checks b-u <= KMAX_SPAN in the split 24-bit math/TCAM tables
     * below.  The high/low split avoids a wide compare in T2NA action RAM. */

    /* Split control guards.  T2NA action RAM does subtraction in a keyless
     * math action and narrow TCAMs turn the split high/low result into one
     * bit; no metadata branch is needed inside an action. */
    action a_guard_noop() { }
    action a_control_span_math() {
        m.span_d = m.ctrl_b - m.ctrl_u;
    }
    table t_control_span_math {
        key = { m.subtype : exact; }
        actions = { a_control_span_math; a_guard_noop; }
        const entries = { CTRL_SPEND_CLAIM : a_control_span_math(); }
        size = 8;
        default_action = a_guard_noop();
    }
    action a_control_span_ok() { m.span_ok = 1w1; }
    action a_control_span_bad() { m.span_ok = 1w0; }
    table t_control_span {
        key = { m.subtype : exact; m.span_d : ternary; }
        actions = { a_control_span_ok; a_control_span_bad; }
        const entries = {
            /* REQUEST/CLEAR have no CLAIM boundary.  For CLAIM, d is unsigned
             * in the RFC1982 forward half-space; accept 0..2047 as one aligned
             * TCAM prefix and 2048 exactly.  Negative/forward values >=2049
             * miss to the fail-closed default. */
            (CTRL_REQUEST,     _) : a_control_span_ok();
            (CTRL_CLEAR_ACK,   _) : a_control_span_ok();
            (CTRL_SPEND_CLAIM, 24w0x000000 &&& 24w0xFFF800)
                : a_control_span_ok();
            (CTRL_SPEND_CLAIM, 24w2048)
                : a_control_span_ok();
        }
        size = 16;
        default_action = a_control_span_bad();
    }

    action a_control_bundle_math() {
        m.scratch_hi = m.q_req - m.q_cfg;
        m.scratch_lo = m.h_req - m.h_cfg;
    }
    table t_control_bundle_math {
        key = { m.subtype : exact; }
        actions = { a_control_bundle_math; a_guard_noop; }
        const entries = {
            CTRL_REQUEST     : a_control_bundle_math();
            CTRL_SPEND_CLAIM : a_control_bundle_math();
            CTRL_CLEAR_ACK   : a_control_bundle_math();
        }
        size = 16;
        default_action = a_guard_noop();
    }
    action a_control_bundle_ok() { m.bundle_eq = 1w1; }
    action a_control_bundle_bad() { m.bundle_eq = 1w0; }
    table t_control_bundle {
        key = { m.subtype : exact; m.scratch_hi : ternary; m.scratch_lo : ternary; }
        actions = { a_control_bundle_ok; a_control_bundle_bad; }
        const entries = {
            (CTRL_REQUEST,     8w0, 16w0) : a_control_bundle_ok();
            (CTRL_SPEND_CLAIM, 8w0, 16w0) : a_control_bundle_ok();
            (CTRL_CLEAR_ACK,   8w0, 16w0) : a_control_bundle_ok();
            (CTRL_REQUEST,     _,    _)   : a_control_bundle_bad();
            (CTRL_SPEND_CLAIM, _,    _)   : a_control_bundle_bad();
            (CTRL_CLEAR_ACK,   _,    _)   : a_control_bundle_bad();
        }
        size = 16;
        default_action = a_control_bundle_ok();
    }

    action a_control_cap_ok() { m.cap_ok = 1w1; }
    action a_control_cap_bad() { m.cap_ok = 1w0; }
    table t_control_cap {
        key = {
            m.subtype : exact;
            hdr.rc_control.queue_tokens[15:8] : exact;
            hdr.rc_control.holding_credits[15:8] : exact;
            m.h_cfg[15:8] : exact;
        }
        actions = { a_control_cap_ok; a_control_cap_bad; }
        const entries = {
            (CTRL_REQUEST,     8w0, 8w0, 8w0) : a_control_cap_ok();
            (CTRL_SPEND_CLAIM, 8w0, 8w0, 8w0) : a_control_cap_ok();
            (CTRL_CLEAR_ACK,   8w0, 8w0, 8w0) : a_control_cap_ok();
        }
        size = 16;
        default_action = a_control_cap_bad();
    }

    action a_control_path_math() {
        m.scratch_hi = m.ctrl_old_path - m.cfg_old_path;
        m.tag_dl_hi = m.ctrl_new_path - m.cfg_new_path;
        m.tag_dl_lo = m.ctrl_cost - m.cfg_cost;
    }
    table t_control_path_math {
        key = { m.subtype : exact; }
        actions = { a_control_path_math; a_guard_noop; }
        const entries = {
            CTRL_REQUEST     : a_control_path_math();
            CTRL_SPEND_CLAIM : a_control_path_math();
            CTRL_CLEAR_ACK   : a_control_path_math();
        }
        size = 8;
        default_action = a_guard_noop();
    }
    action a_control_path_ok() { m.path_ok = 1w1; }
    action a_control_path_bad() { m.path_ok = 1w0; }
    table t_control_path {
        key = {
            m.subtype    : exact;
            m.scratch_hi : ternary;
            m.tag_dl_hi  : ternary;
            m.tag_dl_lo  : ternary;
        }
        actions = { a_control_path_ok; a_control_path_bad; }
        const entries = {
            /* REQUEST precedes the committed route; CLEAR carries the owner
             * digest.  Only CLAIM is bound to the CP path-id/cost triple. */
            (CTRL_REQUEST,     _,                 _,                 _)
                : a_control_path_ok();
            (CTRL_SPEND_CLAIM, 8w0x00 &&& 8w0xFF, 8w0x00 &&& 8w0xFF,
             16w0x0000 &&& 16w0xFFFF)
                : a_control_path_ok();
            (CTRL_CLEAR_ACK,   _,                 _,                 _)
                : a_control_path_ok();
        }
        size = 16;
        default_action = a_control_path_bad();
    }
    action a_control_context_ok() { m.context_ok = 1w1; }
    action a_control_context_bad() { m.context_ok = 1w0; }
    table t_control_context {
        key = { m.subtype : exact; m.span_ok : exact;
                m.bundle_eq : exact; m.path_ok : exact; m.cap_ok : exact; }
        actions = { a_control_context_ok; a_control_context_bad; }
        const entries = {
            (CTRL_REQUEST,     1w1, 1w1, 1w1, 1w1) : a_control_context_ok();
            (CTRL_SPEND_CLAIM, 1w1, 1w1, 1w1, 1w1) : a_control_context_ok();
            (CTRL_SPEND_CLAIM, 1w0, 1w1, 1w1, 1w1) : a_control_context_bad();
            (CTRL_SPEND_CLAIM, 1w1, 1w0, 1w1, 1w1) : a_control_context_bad();
            (CTRL_SPEND_CLAIM, 1w1, 1w1, 1w0, 1w1) : a_control_context_bad();
            (CTRL_CLEAR_ACK,   1w1, 1w1, 1w1, 1w1) : a_control_context_ok();
            (CTRL_CLEAR_ACK,   1w0, 1w1, 1w1, 1w1) : a_control_context_bad();
            (CTRL_CLEAR_ACK,   1w1, 1w0, 1w1, 1w1) : a_control_context_bad();
        }
        size = 32;
        default_action = a_control_context_bad();
    }

    /* Ordinary CLEAR must observe both drain-marker state and zero reserved
     * FIFO occupancy before owner/ledger retirement is authorized. */
    action a_clear_occ_peek() { m.rv_occ = occ_peek_ra.execute(m.ctx); }
    action a_clear_occ_noop() { m.rv_occ = 8w0; }
    table t_clear_occ_peek {
        key = { m.is_control : exact; m.role : exact; m.subtype : exact; }
        actions = { a_clear_occ_peek; a_clear_occ_noop; }
        const entries = {
            (1w1, ROLE_DST, CTRL_CLEAR_ACK) : a_clear_occ_peek();
        }
        size = 8;
        default_action = a_clear_occ_noop();
    }
    action a_clear_fence_peek() { m.rv_fence = fence_peek_ra.execute(m.ctx); }
    action a_clear_fence_noop() { m.rv_fence = FENCE_IDLE; }
    table t_clear_fence_peek {
        key = { m.is_control : exact; m.role : exact; m.subtype : exact; }
        actions = { a_clear_fence_peek; a_clear_fence_noop; }
        const entries = {
            (1w1, ROLE_DST, CTRL_CLEAR_ACK) : a_clear_fence_peek();
        }
        size = 8;
        default_action = a_clear_fence_noop();
    }
    action a_clear_ready() {
        m.occ_zero = 1w1; m.fence_ready = 1w1; m.clear_ready = 1w1;
    }
    action a_clear_not_ready() {
        m.occ_zero = 1w0; m.fence_ready = 1w0; m.clear_ready = 1w0;
    }
    table t_clear_guard {
        key = { m.is_control : exact; m.role : exact; m.subtype : exact;
                m.rv_occ : exact; m.rv_fence : exact; }
        actions = { a_clear_ready; a_clear_not_ready; }
        const entries = {
            (1w1, ROLE_DST, CTRL_CLEAR_ACK, 8w0, FENCE_DRAIN)
                : a_clear_ready();
        }
        size = 32;
        default_action = a_clear_not_ready();
    }

    action a_grant_inc() {
        bit<32> g = grant_inc_ra.execute(32w0);
        m.rv_grant = g;
        m.owner_expected = 32w0;
        m.owner_new = (bit<32>) (ST_GRANTED ++ (bit<24>) g[23:0]);
    }
    action a_grant_skip() {
        m.rv_grant = 32w0;
        m.owner_expected = 32w0;
        m.owner_new = (bit<32>) (ST_GRANTED ++ 24w0);
    }
    table t_grant {
        key = { m.grant_en : exact; }
        actions = { a_grant_inc; a_grant_skip; }
        const entries = {
            1w1 : a_grant_inc();
        }
        size = 2;
        default_action = a_grant_skip();
    }

    /* Five narrow tables avoid the unsupported >32-bit SALU return.  A
     * RegisterAction result is carried as a whole 32-bit metadata word; all
     * slicing happens only after crossing another table boundary. */
    action a_boundary_hi_pre() {
        m.rv_boundary_hi = boundary_hi_peek_clr_ra.execute(m.ctx);
    }
    table t_boundary_state {
        actions = { a_boundary_hi_pre; }
        default_action = a_boundary_hi_pre();
        size = 1;
    }

    action a_boundary_guard() {
        bit<32> hi = m.rv_boundary_hi;
        m.boundaries_valid = (bit<1>) hi[31:31];
        m.rv_bu_hi = (bit<8>) hi[23:16];
        m.rv_bu_lo = (bit<16>) hi[15:0];
        m.data_bu_hi = (bit<8>) hi[23:16];
        m.data_bu_lo = (bit<16>) hi[15:0];
        m.rv_bu24 = (bit<24>) (hi[23:16] ++ hi[15:0]);
        m.rv_bb_hi = 8w0;
        m.rv_bb_lo = 16w0;
        m.rv_bb24 = 24w0;
        m.boundary_arm = 1w0;
    }
    table t_boundary_guard {
        actions = { a_boundary_guard; }
        default_action = a_boundary_guard();
        size = 1;
    }
    action a_boundary_low() {
        m.rv_boundary_lo = boundary_lo_ra.execute(m.ctx);
    }
    table t_boundary_low {
        actions = { a_boundary_low; }
        default_action = a_boundary_low();
        size = 1;
    }

    action a_boundary_hi_commit() {
        m.rv_boundary_hi = boundary_hi_commit_ra.execute(m.ctx);
    }
    table t_boundary_hi_commit {
        actions = { a_boundary_hi_commit; }
        default_action = a_boundary_hi_commit();
        size = 1;
    }

    action a_boundary_unpack() {
        bit<32> hi = m.rv_boundary_hi;
        bit<32> lo = m.rv_boundary_lo;
        m.boundaries_valid = (bit<1>) hi[31:31];
        m.rv_bu_hi = (bit<8>) hi[23:16];
        m.rv_bu_lo = (bit<16>) hi[15:0];
        m.data_bu_hi = (bit<8>) hi[23:16];
        m.data_bu_lo = (bit<16>) hi[15:0];
        m.rv_bu24 = (bit<24>) (hi[23:16] ++ hi[15:0]);
        m.rv_bb_hi = (bit<8>) lo[23:16];
        m.rv_bb_lo = (bit<16>) lo[15:0];
        m.rv_bb24 = (bit<24>) (lo[23:16] ++ lo[15:0]);
    }
    table t_boundary_unpack {
        actions = { a_boundary_unpack; }
        default_action = a_boundary_unpack();
        size = 1;
    }

    action a_owner_peek() {
        bit<32> r = owner_peek_ra.execute(m.ctx);
        m.old_owner_state = (bit<8>) r[31:24];
        m.owner_state = m.old_owner_state;
        m.rv_owner = r;
        m.grant_eq = 1w0;
        m.owner_expected = r;
        m.owner_new = (bit<32>) (ST_CLAIMED ++ (bit<24>) m.grant[23:0]);
        m.owner_written = 1w0;
        m.owner_code = 8w0;
    }
    table t_owner_peek {
        actions = { a_owner_peek; }
        default_action = a_owner_peek();
        size = 1;
    }

    action a_ledger_peek() {
        bit<32> r = ledger_peek_ra.execute(m.ledger_idx);
        m.rv_ledger = r;
        m.ledger_expected = r;
        m.pool_ok = 1w0;
        m.q_full = 1w0;
        m.h_full = 1w0;
        m.old_pool = (bit<8>) r[27:21];
        m.old_q = (bit<8>) r[20:13];
        m.old_h = (bit<8>) r[12:5];
    }
    table t_ledger_peek {
        actions = { a_ledger_peek; }
        default_action = a_ledger_peek();
        size = 1;
    }

    /* Unconditional arithmetic only.  Saturation and branch selection happen in
     * the apply block; packing crosses another action boundary. */
    /* One arithmetic table and one TCAM pack/authorize table replace the old
     * branchy action.  Keep borrow/capability results as separate one-bit PHV
     * fields; assembling them with constants in one SALU action creates an
     * illegal mixed-operand byte on Tofino2. */
    action a_ledger_prep_request() {
        bit<8> hcfg = (bit<8>) m.h_cfg[7:0];
        bit<9> dq = (1w0 ++ m.old_q) + (1w0 ++ m.q_cfg);
        bit<17> dh = (9w0 ++ m.old_h) + (9w0 ++ hcfg);
        m.q_new = (bit<8>) dq[7:0];
        m.h_expected = dh[15:0];
        m.pool_new = m.old_pool;
        m.pool_ok = 1w1;
        m.q_full = dq[8:8];
        m.h_full = dh[16:16];
        m.owner_code = (bit<8>) m.rv_ledger[4:0];
    }
    action a_ledger_prep_claim() {
        bit<8> hcfg = (bit<8>) m.h_cfg[7:0];
        bit<9> dq = (1w0 ++ m.old_q) - (1w0 ++ m.q_cfg);
        bit<17> dh = (9w0 ++ m.old_h) - (9w0 ++ hcfg);
        bit<9> dcap = (1w0 ++ m.old_pool) -
                      (1w0 ++ (bit<8>) POOL_FIFOS);
        m.q_new = m.old_q - m.q_cfg;
        m.h_expected = 8w0 ++ (m.old_h - hcfg);
        m.pool_new = m.old_pool + 8w1;
        m.pool_ok = dcap[8:8];
        m.q_full = dq[8:8];
        m.h_full = dh[16:16];
        m.owner_code = (bit<8>) m.rv_ledger[4:0];
    }
    action a_ledger_prep_return() {
        bit<8> hcfg = (bit<8>) m.h_cfg[7:0];
        bit<9> dq = (1w0 ++ m.old_q) - (1w0 ++ m.q_cfg);
        bit<17> dh = (9w0 ++ m.old_h) - (9w0 ++ hcfg);
        m.q_new = m.old_q - m.q_cfg;
        m.h_expected = 8w0 ++ (m.old_h - hcfg);
        m.pool_new = m.old_pool;
        m.pool_ok = 1w1;
        m.q_full = dq[8:8];
        m.h_full = dh[16:16];
        m.owner_code = (bit<8>) m.rv_ledger[4:0];
    }
    action a_ledger_prep_clear() {
        bit<8> hcfg = (bit<8>) m.h_cfg[7:0];
        bit<9> dq = (1w0 ++ m.old_q) - (1w0 ++ m.q_cfg);
        bit<17> dh = (9w0 ++ m.old_h) - (9w0 ++ hcfg);
        bit<9> dp = (1w0 ++ m.old_pool) - 9w1;
        m.q_new = m.old_q - m.q_cfg;
        m.h_expected = 8w0 ++ (m.old_h - hcfg);
        m.pool_new = m.old_pool - 8w1;
        m.pool_ok = dp[8:8];
        m.q_full = dq[8:8];
        m.h_full = dh[16:16];
        m.owner_code = (bit<8>) m.rv_ledger[4:0];
    }
    action a_ledger_prep_noop() {
        m.q_new = m.old_q;
        m.h_expected = 8w0 ++ m.old_h;
        m.pool_new = m.old_pool;
        m.pool_ok = 1w1;
        m.q_full = 1w0;
        m.h_full = 1w0;
        m.owner_code = (bit<8>) m.rv_ledger[4:0];
    }
    table t_ledger_math {
        key = { m.subtype : exact; }
        actions = {
            a_ledger_prep_request; a_ledger_prep_claim;
            a_ledger_prep_return; a_ledger_prep_clear;
            a_ledger_prep_noop;
        }
        const entries = {
            CTRL_REQUEST       : a_ledger_prep_request();
            CTRL_SPEND_CLAIM   : a_ledger_prep_claim();
            CTRL_RETURN_UNUSED : a_ledger_prep_return();
            CTRL_CLEAR_ACK     : a_ledger_prep_clear();
        }
        size = 16;
        default_action = a_ledger_prep_noop();
    }

    action a_ledger_pack_noop() { }
    action a_req_admit_code0() {
        m.owner_code = 8w1; m.req_valid = 1w1;
        m.q_full = 1w0; m.h_full = 1w0; m.pool_ok = 1w1;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_req_admit_keep() {
        m.req_valid = 1w1;
        m.q_full = 1w0; m.h_full = 1w0; m.pool_ok = 1w1;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_claim_ok() {
        m.pool_ok = 1w1; m.owner_code = 8w2;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.old_q ++ m.old_h ++ 5w2);
    }
    action a_refund_qq_hh() {
        m.pool_ok = 1w1;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.old_pool ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_refund_zq_hh() {
        m.pool_ok = 1w1; m.q_new = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.old_pool ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_refund_qq_zh() {
        m.pool_ok = 1w1; m.h_expected = 16w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.old_pool ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_refund_zq_zh() {
        m.pool_ok = 1w1; m.q_new = 8w0; m.h_expected = 16w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.old_pool ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_refund_retire() {
        m.pool_ok = 1w1; m.q_new = 8w0; m.h_expected = 16w0;
        m.owner_code = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.old_pool ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ 5w0);
    }

    action a_clear_qq_hh_keep_pool() {
        m.pool_ok = 1w1;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_zq_hh_keep_pool() {
        m.pool_ok = 1w1; m.q_new = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_qq_zh_keep_pool() {
        m.pool_ok = 1w1; m.h_expected = 16w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_zq_zh_keep_pool() {
        m.pool_ok = 1w1; m.q_new = 8w0; m.h_expected = 16w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_qq_hh_zero_pool() {
        m.pool_ok = 1w1; m.pool_new = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_zq_hh_zero_pool() {
        m.pool_ok = 1w1; m.q_new = 8w0; m.pool_new = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_qq_zh_zero_pool() {
        m.pool_ok = 1w1; m.h_expected = 16w0; m.pool_new = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ m.owner_code[4:0]);
    }
    action a_clear_zq_zh_zero_pool() {
        m.pool_ok = 1w1; m.q_new = 8w0; m.h_expected = 16w0;
        m.pool_new = 8w0; m.owner_code = 8w0;
        m.ledger_new = (bit<32>)
            (4w0 ++ m.pool_new ++ m.q_new ++
             (bit<8>) m.h_expected[7:0] ++ 5w0);
    }

    table t_ledger_pack {
        key = {
            m.subtype            : exact;
            m.context_ok         : exact;
            m.pool_ok            : exact;
            m.q_full             : exact;
            m.h_full             : exact;
            m.old_pool           : ternary;
            m.q_new              : ternary;
            m.h_expected[15:8]   : ternary;
            m.h_expected[7:0]    : ternary;
            m.rv_ledger[4:0]     : ternary;
        }
        actions = {
            a_ledger_pack_noop;
            a_req_admit_code0; a_req_admit_keep;
            a_claim_ok;
            a_refund_qq_hh; a_refund_zq_hh;
            a_refund_qq_zh; a_refund_zq_zh; a_refund_retire;
            a_clear_qq_hh_keep_pool; a_clear_zq_hh_keep_pool;
            a_clear_qq_zh_keep_pool; a_clear_zq_zh_keep_pool;
            a_clear_qq_hh_zero_pool; a_clear_zq_hh_zero_pool;
            a_clear_qq_zh_zero_pool; a_clear_zq_zh_zero_pool;
        }
        const entries = {
            /* REQUEST: no q/h carry, q in 0..16 and h in 0..240.
             * Ternary masks split the byte ranges into TCAM prefixes. */
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0x00 &&& 8w0x80, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0x00 &&& 8w0x80, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0x80 &&& 8w0xC0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0x80 &&& 8w0xC0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0xC0 &&& 8w0xE0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0xC0 &&& 8w0xE0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0xE0 &&& 8w0xF0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0xE0 &&& 8w0xF0, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0,                8w240, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0,                8w240, 5w0) : a_req_admit_code0();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0x00 &&& 8w0x80, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0x00 &&& 8w0x80, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0x80 &&& 8w0xC0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0x80 &&& 8w0xC0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0xC0 &&& 8w0xE0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0xC0 &&& 8w0xE0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0, 8w0xE0 &&& 8w0xF0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0, 8w0xE0 &&& 8w0xF0, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _, 8w0x00 &&& 8w0xF0, 8w0,                8w240, _) : a_req_admit_keep();
            (CTRL_REQUEST, 1w1, 1w1, 1w0, 1w0, _,                 8w16, 8w0,                8w240, _) : a_req_admit_keep();

            (CTRL_SPEND_CLAIM,   1w0, 1w1, 1w1, 1w1, 8w0, 8w0, 8w0, 8w0, _) : a_refund_retire();
            (CTRL_RETURN_UNUSED, 1w1, 1w1, 1w1, 1w1, 8w0, 8w0, 8w0, 8w0, _) : a_refund_retire();

            (CTRL_SPEND_CLAIM, 1w1, 1w1, 1w0, 1w0, _, _, _, _, _) : a_claim_ok();
            (CTRL_SPEND_CLAIM, 1w0, 1w1, 1w0, 1w0, _, _, _, _, _) : a_refund_qq_hh();
            (CTRL_SPEND_CLAIM, 1w0, 1w1, 1w1, 1w0, _, _, _, _, _) : a_refund_zq_hh();
            (CTRL_SPEND_CLAIM, 1w0, 1w1, 1w0, 1w1, _, _, _, _, _) : a_refund_qq_zh();
            (CTRL_SPEND_CLAIM, 1w0, 1w1, 1w1, 1w1, _, _, _, _, _) : a_refund_zq_zh();

            (CTRL_RETURN_UNUSED, 1w1, 1w1, 1w0, 1w0, _, _, _, _, _) : a_refund_qq_hh();
            (CTRL_RETURN_UNUSED, 1w1, 1w1, 1w1, 1w0, _, _, _, _, _) : a_refund_zq_hh();
            (CTRL_RETURN_UNUSED, 1w1, 1w1, 1w0, 1w1, _, _, _, _, _) : a_refund_qq_zh();
            (CTRL_RETURN_UNUSED, 1w1, 1w1, 1w1, 1w1, _, _, _, _, _) : a_refund_zq_zh();

            (CTRL_CLEAR_ACK, 1w1, 1w1, 1w0, 1w0, _, _, _, _, _) : a_clear_qq_hh_keep_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w1, 1w1, 1w0, _, _, _, _, _) : a_clear_zq_hh_keep_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w1, 1w0, 1w1, _, _, _, _, _) : a_clear_qq_zh_keep_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w1, 1w1, 1w1, _, _, _, _, _) : a_clear_zq_zh_keep_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w0, 1w0, 1w0, _, _, _, _, _) : a_clear_qq_hh_zero_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w0, 1w1, 1w0, _, _, _, _, _) : a_clear_zq_hh_zero_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w0, 1w0, 1w1, _, _, _, _, _) : a_clear_qq_zh_zero_pool();
            (CTRL_CLEAR_ACK, 1w1, 1w0, 1w1, 1w1, _, _, _, _, _) : a_clear_zq_zh_zero_pool();
        }
        size = 128;
        default_action = a_ledger_pack_noop();
    }

    action a_owner_exec_request() {
        m.owner_attempt = 1w1;
        m.owner_expected = 32w0;
        m.owner_new = (bit<32>)
            (ST_GRANTED ++ (bit<24>) m.rv_grant[23:0]);
        m.rv_owner = owner_set_ra.execute(m.ctx);
    }
    action a_owner_exec_claim() {
        m.owner_attempt = 1w1;
        m.rv_owner = owner_set_ra.execute(m.ctx);
    }
    action a_owner_exec_claim_reject() {
        m.owner_attempt = 1w1;
        m.owner_new = 32w0;
        m.rv_owner = owner_clear_ra.execute(m.ctx);
    }
    action a_owner_exec_return() {
        m.owner_attempt = 1w1;
        m.owner_new = 32w0;
        m.rv_owner = owner_clear_ra.execute(m.ctx);
    }
    action a_owner_exec_clear() {
        m.owner_attempt = 1w1;
        m.owner_new = 32w0;
        m.rv_owner = owner_clear_ra.execute(m.ctx);
    }
    action a_owner_exec_tail() {
        m.owner_attempt = 1w1;
        m.owner_expected = (bit<32>)
            ((bit<8>) m.old_owner_state ++ (bit<24>) m.grant[23:0]);
        m.owner_new = (bit<32>) (ST_OPEN ++ (bit<24>) m.grant[23:0]);
        m.rv_owner = owner_set_ra.execute(m.ctx);
    }
    action a_owner_exec_noop() {
        m.owner_attempt = 1w0;
        m.rv_owner = (bit<32>) (m.owner_state ++ (bit<24>) m.grant[23:0]);
    }

    table t_owner_commit {
        key = {
            m.is_control       : exact;
            m.subtype          : exact;
            m.old_owner_state  : exact;
            m.req_valid        : exact;
            m.grant_eq         : exact;
            m.context_ok       : exact;
            m.pool_ok          : exact;
            m.clear_ready      : exact;
            m.is_tail          : exact;
            m.is_succ          : exact;
        }
        actions = {
            a_owner_exec_request; a_owner_exec_claim;
            a_owner_exec_claim_reject;
            a_owner_exec_return; a_owner_exec_clear;
            a_owner_exec_tail; a_owner_exec_noop;
        }
        const entries = {
            (1w1, CTRL_REQUEST,       ST_FREE,    1w1, 1w0, 1w1, 1w0, 1w0, 1w0, 1w0)
                : a_owner_exec_request();
            (1w1, CTRL_SPEND_CLAIM,   ST_GRANTED, 1w0, 1w1, 1w1, 1w1, 1w0, 1w0, 1w0)
                : a_owner_exec_claim();
            (1w1, CTRL_SPEND_CLAIM,   ST_GRANTED, 1w0, 1w1, 1w0, 1w1, 1w0, 1w0, 1w0)
                : a_owner_exec_claim_reject();
            (1w1, CTRL_RETURN_UNUSED, ST_GRANTED, 1w0, 1w1, 1w1, 1w0, 1w0, 1w0, 1w0)
                : a_owner_exec_return();
            (1w1, CTRL_CLEAR_ACK,     ST_CLAIMED, 1w0, 1w1, 1w1, 1w0, 1w1, 1w0, 1w0)
                : a_owner_exec_clear();
            (1w1, CTRL_CLEAR_ACK,     ST_OPEN,    1w0, 1w1, 1w1, 1w0, 1w1, 1w0, 1w0)
                : a_owner_exec_clear();
            (1w0, 8w0,                 ST_CLAIMED, 1w0, 1w1, 1w1, 1w1, 1w0, 1w1, 1w0)
                : a_owner_exec_tail();
        }
        size = 128;
        default_action = a_owner_exec_noop();
    }

    action a_ledger_commit_request() { ledger_set_ra.execute(m.ledger_idx); }
    action a_ledger_commit_claim() {
        ledger_claim_add_ra.execute(m.ledger_idx);
    }
    action a_ledger_commit_refund() { ledger_clear_ra.execute(m.ledger_idx); }
    action a_ledger_commit_clear() { ledger_clear_ra.execute(m.ledger_idx); }
    action a_ledger_commit_noop() { }
    table t_ledger_commit {
        key = {
            m.subtype         : exact;
            m.old_owner_state : exact;
            m.req_valid       : exact;
            m.grant_eq        : exact;
            m.context_ok      : exact;
            m.pool_ok         : exact;
            m.clear_ready     : exact;
            m.owner_written   : exact;
        }
        actions = {
            a_ledger_commit_request; a_ledger_commit_claim;
            a_ledger_commit_refund;
            a_ledger_commit_clear; a_ledger_commit_noop;
        }
        const entries = {
            (CTRL_REQUEST,       ST_FREE,    1w1, 1w0, 1w1, 1w0, 1w0, 1w1)
                : a_ledger_commit_request();
            (CTRL_SPEND_CLAIM,   ST_GRANTED, 1w0, 1w1, 1w1, 1w1, 1w0, 1w1)
                : a_ledger_commit_claim();
            (CTRL_SPEND_CLAIM,   ST_GRANTED, 1w0, 1w1, 1w0, 1w1, 1w0, 1w1)
                : a_ledger_commit_refund();
            (CTRL_RETURN_UNUSED, ST_GRANTED, 1w0, 1w1, 1w1, 1w0, 1w0, 1w1)
                : a_ledger_commit_clear();
            (CTRL_CLEAR_ACK,     ST_CLAIMED, 1w0, 1w1, 1w1, 1w0, 1w1, 1w1)
                : a_ledger_commit_clear();
            (CTRL_CLEAR_ACK,     ST_OPEN,    1w0, 1w1, 1w1, 1w0, 1w1, 1w1)
                : a_ledger_commit_clear();
        }
        size = 64;
        default_action = a_ledger_commit_noop();
    }

    /* One stateless candidate builder and one stateful cursor table.  The
     * same table arms/clears control flows and advances data packets; thus
     * cursor_reg has exactly one attached table in the program. */
    action a_cursor_build_candidates() {
        bit<24> nxt = hdr.bth.psn + 24w1;
        bit<16> nxt_lo = nxt[15:0];
        bit<8>  nxt_hi = nxt[23:16];
        m.cur_expected_word = ST_CLAIMED ++ UNSET_PSN_HI ++ UNSET_PSN_LO;
        m.cur_preopen_word = ST_PREOPEN ++ m.data_bu_hi ++ m.data_bu_lo;
        m.cur_open_pkt_word = ST_OPEN ++ hdr.bth.psn[23:16] ++ hdr.bth.psn[15:0];
        m.cur_new_word = ST_OPEN ++ nxt_hi ++ nxt_lo;
    }
    table t_cursor_setup {
        actions = { a_cursor_build_candidates; }
        default_action = a_cursor_build_candidates();
        size = 1;
    }

    action a_cur_unpack(bit<32> r) {
        m.old_cur_state = (bit<8>) r[31:24];
        m.rv_cur_state = (bit<8>) r[31:24];
        m.rv_cur_psn_hi = (bit<8>) r[23:16];
        m.rv_cur_psn_lo = (bit<16>) r[15:0];
        m.rv_cur24 = (bit<24>) (m.rv_cur_psn_hi ++ m.rv_cur_psn_lo);
    }
    action a_cur_arm() { bit<32> r = cur_arm_ra.execute(m.ctx); a_cur_unpack(r); }
    action a_cur_clear() { bit<32> r = cur_clear_ra.execute(m.ctx); a_cur_unpack(r); }
    action a_cur_data_tail() { bit<32> r = cur_tail_ra.execute(m.ctx); a_cur_unpack(r); }
    action a_cur_data_succ() { bit<32> r = cur_succ_ra.execute(m.ctx); a_cur_unpack(r); }
    action a_cur_noop() { }
    table t_cursor_state {
        key = {
            m.is_control     : exact;
            m.subtype        : exact;
            m.is_tail        : exact;
            m.is_succ        : exact;
            m.context_ok     : exact;
            m.pool_ok        : exact;
            m.clear_ready    : exact;
            m.owner_written  : ternary;
        }
        actions = { a_cur_arm; a_cur_clear; a_cur_data_tail; a_cur_data_succ; a_cur_noop; }
        const entries = {
            (1w1, CTRL_SPEND_CLAIM, 1w0, 1w0, 1w1, 1w1, 1w0, 1w1)
                : a_cur_arm();
            (1w1, CTRL_CLEAR_ACK,   1w0, 1w0, 1w1, 1w0, 1w1, 1w1)
                : a_cur_clear();
            (1w0, 8w0, 1w1, 1w0, 1w1, 1w1, 1w0, _)
                : a_cur_data_tail();
            (1w0, 8w0, 1w0, 1w1, 1w1, 1w1, 1w0, _)
                : a_cur_data_succ();
        }
        size = 64;
        default_action = a_cur_noop();
    }

    /* Late occupancy state.  Data packets hit at most this one stateful
     * table; marker post and CLEAR also read/clear occupancy here. */
    action a_occ_peek() {
        m.rv_occ = occ_peek_ra.execute(m.ctx);
        m.occ_write = 1w0;
    }
    action a_occ_inc() {
        m.rv_occ = occ_inc_ra.execute(m.ctx);
        m.occ_write = 1w1;
    }
    action a_occ_dec() {
        m.rv_occ = occ_dec_ra.execute(m.ctx);
        m.occ_write = 1w1;
    }
    action a_occ_clear() {
        m.rv_occ = occ_clear_ra.execute(m.ctx);
        m.occ_write = 1w1;
    }
    action a_occ_noop() { m.occ_write = 1w0; }
    table t_occ_state {
        key = {
            m.is_control      : exact;
            m.role            : exact;
            m.subtype         : exact;
            m.rv_owner[31:24] : exact;
            m.l_op            : exact;
            m.is_rcdata       : exact;
            m.cur_cls         : exact;
            m.from_fifo       : exact;
        }
        actions = {
            a_occ_inc; a_occ_dec; a_occ_clear; a_occ_noop;
        }
        const entries = {
            (1w1, ROLE_DST, CTRL_CLEAR_ACK, ST_FREE, 8w4,
             1w0, 8w0, 1w0)
                : a_occ_clear();
            (1w0, ROLE_DST, 8w0, 8w0, 8w0, 1w1, 8w3, 1w0)
                : a_occ_inc();
            (1w0, ROLE_DST, 8w0, 8w0, 8w0, 1w1, 8w4, 1w0)
                : a_occ_inc();
            (1w0, ROLE_DST, 8w0, 8w0, 8w0, 1w1, 8w5, 1w0)
                : a_occ_inc();
            (1w0, ROLE_DST, 8w0, 8w0, 8w0, 1w1, 8w1, 1w1)
                : a_occ_dec();
        }
        size = 64;
        default_action = a_occ_noop();
    }

    /* Marker-only stateful views.  They let the short drain-marker path exit
     * before the main RC_DATA dependency graph without applying the normal
     * occ/fence tables a second time. */
    action a_marker_occ_peek() {
        m.marker_rv_occ = occ_peek_ra.execute(m.ctx);
        m.marker_fence_write = 1w0;
    }
    action a_marker_occ_noop() { m.marker_fence_write = 1w0; }
    table t_occ_marker {
        key = { m.marker_post : exact; }
        actions = { a_marker_occ_peek; a_marker_occ_noop; }
        const entries = { 1w1 : a_marker_occ_peek(); }
        size = 2;
        default_action = a_marker_occ_noop();
    }

    /* Fence transitions are intentionally separate from the data-plane
     * occupancy update.  A post-recirculation marker reaches this table only
     * after t_occ_state has observed rv_occ == 0. */
    action a_fence_arm() {
        m.rv_fence = fence_arm_ra.execute(m.ctx);
        m.fence_write = 1w1;
    }
    action a_fence_drain() {
        m.rv_fence = fence_drain_ra.execute(m.ctx);
        m.fence_write = 1w1;
    }
    action a_fence_clear() {
        m.rv_fence = fence_clear_ra.execute(m.ctx);
        m.fence_write = 1w1;
    }
    action a_fence_noop() { m.fence_write = 1w0; }
    table t_fence_state {
        key = {
            m.is_control    : exact;
            m.role          : exact;
            m.subtype       : exact;
            m.owner_code    : exact;
            m.clear_ready   : exact;
        }
        actions = { a_fence_clear; a_fence_noop; }
        const entries = {
            (1w1, ROLE_DST, CTRL_CLEAR_ACK, 8w4, 1w1)
                : a_fence_clear();
        }
        size = 16;
        default_action = a_fence_noop();
    }

    action a_marker_fence_arm() {
        m.marker_rv_fence = fence_arm_ra.execute(m.ctx);
        m.marker_fence_write = 1w1;
    }
    action a_marker_fence_drain() {
        m.marker_rv_fence = fence_drain_ra.execute(m.ctx);
        m.marker_fence_write = 1w1;
    }
    action a_marker_fence_noop() { m.marker_fence_write = 1w0; }
    table t_fence_marker {
        key = {
            m.marker_kick : exact;
            m.marker_post    : exact;
            m.marker_rv_occ  : exact;
            m.marker_rv_fence: ternary;
        }
        actions = {
            a_marker_fence_arm; a_marker_fence_drain;
            a_marker_fence_noop;
        }
        const entries = {
            (1w1, 1w0, 8w0, FENCE_IDLE) : a_marker_fence_arm();
            (1w0, 1w1, 8w0, FENCE_ARMED) : a_marker_fence_drain();
        }
        size = 16;
        default_action = a_marker_fence_noop();
    }

    /* Shared narrow PSN classifier actions.  The source Gatekeeper and
     * feeds its final classifier directly, but the source Gatekeeper path
     * still uses these in its u/b relative-position tables. */
    action a_delta_zero() {
        m.delta_zero = 1w1; m.delta_dup = 1w0; m.delta_sign = 1w0;
    }
    action a_delta_dup() {
        m.delta_zero = 1w0; m.delta_dup = 1w1; m.delta_sign = 1w1;
    }
    action a_delta_gap() {
        m.delta_zero = 1w0; m.delta_dup = 1w0; m.delta_sign = 1w0;
    }
    action a_delta_old() {
        m.delta_zero = 1w0; m.delta_dup = 1w0; m.delta_sign = 1w1;
    }
    action a_left_zero() { m.left_zero = 1w1; m.left_sign = 1w0; }
    action a_left_nonneg() { m.left_zero = 1w0; m.left_sign = 1w0; }
    action a_left_old() { m.left_zero = 1w0; m.left_sign = 1w1; }

    /* Each subtraction is local to one action and only the split high/low
     * slices cross the table boundary.  Do not branch in these actions:
     * T2NA only permits simple comparisons of action-data parameters. */
    /* One math table computes packet position against both immutable
     * boundaries and exposes split 24-bit distances.  T2NA action RAM cannot
     * compare metadata in an action, so two tiny match tables below classify
     * the narrow high/low results.  This replaces six old tables with three. */
    action a_tag_relative_wide() {
        bit<24> bu = m.rv_bu24;
        bit<24> bb = m.rv_bb24;
        bit<24> du = hdr.bth.psn - bu;
        bit<24> dl = bb - hdr.bth.psn;
        m.tag_du_hi = du[23:16];
        m.tag_du_lo = du[15:0];
        m.tag_dl_hi = dl[23:16];
        m.tag_dl_lo = dl[15:0];
        m.tag_d_sign = du[23:23];
        m.tag_l_sign = dl[23:23];
        /* T2NA action RAM cannot branch on metadata/header expressions.
         * The const TCAM t_tag_class performs the TAIL/successor tests and
         * raises m.is_tail / m.is_succ before owner commit. */
    }
    table t_tag_relative_wide {
        actions = { a_tag_relative_wide; }
        default_action = a_tag_relative_wide();
        size = 1;
    }

    /* One stateful TCAM stage both classifies a tagged packet and performs
     * the destination owner transition.  Merging the former tag classifier
     * and owner-data CAS removes one serial dependency on the hot path.  The
     * positive non-zero 24-bit interval is expanded to seven high-byte and
     * sixteen low-halfword prefixes per owner state. */
    action a_tag_tail_claimed() {
        m.is_tail = 1w1; m.is_succ = 1w0; m.owner_state = ST_OPEN;
    }
    action a_tag_tail_preopen() {
        m.is_tail = 1w1; m.is_succ = 1w0; m.owner_state = ST_OPEN;
    }
    action a_tag_succ_claimed() {
        m.is_tail = 1w0; m.is_succ = 1w1; m.owner_state = ST_PREOPEN;
    }
    action a_tag_succ_preopen() {
        m.is_tail = 1w0; m.is_succ = 1w1; m.owner_state = ST_PREOPEN;
    }
    action a_tag_open_data() {
        m.is_tail = 1w0; m.is_succ = 1w1; m.owner_state = ST_OPEN;
    }
    action a_tag_noop() {
        m.is_tail = 1w0; m.is_succ = 1w0;
        m.owner_state = m.old_owner_state;
    }
    table t_tag_class {
        key = {
            m.boundaries_valid : exact;
            m.old_owner_state : exact;
            m.opcode           : exact;
            m.tag_du_hi        : ternary;
            m.tag_du_lo        : ternary;
            m.tag_d_sign       : exact;
            m.tag_l_sign       : exact;
        }
        actions = {
            a_tag_tail_claimed; a_tag_tail_preopen;
            a_tag_succ_claimed; a_tag_succ_preopen; a_tag_open_data;
            a_tag_noop;
        }
        const entries = {
            (1w1, ST_CLAIMED, OP_TAIL, 8w0, 16w0, 1w0, 1w0) : a_tag_tail_claimed();
                        (1w1, ST_CLAIMED, OP_REROUTED, 8w0x01 &&& 8w0x7f, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x02 &&& 8w0x7e, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x04 &&& 8w0x7c, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x08 &&& 8w0x78, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x10 &&& 8w0x70, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x20 &&& 8w0x60, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x40 &&& 8w0x40, _, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x8000 &&& 16w0x8000, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x4000 &&& 16w0xc000, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x2000 &&& 16w0xe000, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x1000 &&& 16w0xf000, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0800 &&& 16w0xf800, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0400 &&& 16w0xfc00, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0200 &&& 16w0xfe00, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0100 &&& 16w0xff00, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0080 &&& 16w0xff80, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0040 &&& 16w0xffc0, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0020 &&& 16w0xffe0, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0010 &&& 16w0xfff0, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0008 &&& 16w0xfff8, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0004 &&& 16w0xfffc, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0002 &&& 16w0xfffe, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0001 &&& 16w0xffff, 1w0, 1w0) : a_tag_succ_claimed();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x01 &&& 8w0x7f, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x02 &&& 8w0x7e, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x04 &&& 8w0x7c, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x08 &&& 8w0x78, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x10 &&& 8w0x70, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x20 &&& 8w0x60, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0x40 &&& 8w0x40, _, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x8000 &&& 16w0x8000, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x4000 &&& 16w0xc000, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x2000 &&& 16w0xe000, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x1000 &&& 16w0xf000, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0800 &&& 16w0xf800, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0400 &&& 16w0xfc00, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0200 &&& 16w0xfe00, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0100 &&& 16w0xff00, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0080 &&& 16w0xff80, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0040 &&& 16w0xffc0, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0020 &&& 16w0xffe0, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0010 &&& 16w0xfff0, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0008 &&& 16w0xfff8, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0004 &&& 16w0xfffc, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0002 &&& 16w0xfffe, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_CLAIMED, OP_REROUTED, 8w0, 16w0x0001 &&& 16w0xffff, 1w0, 1w0) : a_tag_succ_preopen();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x01 &&& 8w0x7f, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x02 &&& 8w0x7e, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x04 &&& 8w0x7c, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x08 &&& 8w0x78, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x10 &&& 8w0x70, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x20 &&& 8w0x60, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0x40 &&& 8w0x40, _, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x8000 &&& 16w0x8000, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x4000 &&& 16w0xc000, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x2000 &&& 16w0xe000, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x1000 &&& 16w0xf000, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0800 &&& 16w0xf800, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0400 &&& 16w0xfc00, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0200 &&& 16w0xfe00, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0100 &&& 16w0xff00, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0080 &&& 16w0xff80, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0040 &&& 16w0xffc0, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0020 &&& 16w0xffe0, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0010 &&& 16w0xfff0, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0008 &&& 16w0xfff8, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0004 &&& 16w0xfffc, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0002 &&& 16w0xfffe, 1w0, 1w0) : a_tag_open_data();
            (1w1, ST_OPEN, OP_REROUTED, 8w0, 16w0x0001 &&& 16w0xffff, 1w0, 1w0) : a_tag_open_data();
        }
        size = 128;
        default_action = a_tag_noop();
    }

    /* Packet-vs-cursor math runs in its own stateless table because the
     * second subtraction operand must be settled metadata after the cursor
     * RegisterAction result crosses a table boundary. */
    action a_cursor_delta_wide() {
        bit<24> cur = m.rv_cur24;
        bit<24> d = hdr.bth.psn - cur;
        m.scratch_hi = d[23:16];
        m.scratch_lo = d[15:0];
        m.delta_sign = d[23:23];
    }
    table t_cursor_delta_wide {
        actions = { a_cursor_delta_wide; }
        default_action = a_cursor_delta_wide();
        size = 1;
    }

    /* Final destination-data classifier is also the RC_DATA commit point.
     * It updates FIFO occupancy, counts, strips/delivers buffered packets,
     * forwards early packets to the TM FIFO, or drops rejects.  Keeping the
     * commit here removes one late global table from the RC_DATA critical
     * path. */
    action a_final_data_inorder() {
        m.cur_cls = 8w1; m.verdict = 6w20; m.event = EV_IN_ORDER;
        rc_data_counters.count(EV_IN_ORDER);
        hdr.ip.total_len = hdr.ip.total_len - 16w16;
        hdr.udp.dst_port = UDP_ROCE_PORT;
        hdr.udp.len = hdr.udp.len - 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setInvalid();
        ig_tm.ucast_egress_port = m.rnic_port;
    }
    action a_final_data_inorder_release() {
        m.cur_cls = 8w1; m.verdict = 6w20; m.event = EV_IN_ORDER;
        bit<8> rv_occ_release = occ_dec_ra.execute(m.ctx);
        rc_data_counters.count(EV_IN_ORDER);
        hdr.ip.total_len = hdr.ip.total_len - 16w16;
        hdr.udp.dst_port = UDP_ROCE_PORT;
        hdr.udp.len = hdr.udp.len - 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setInvalid();
        ig_tm.ucast_egress_port = m.rnic_port;
    }
    action a_final_data_tail() {
        m.cur_cls = 8w2; m.verdict = 6w20; m.event = EV_TAIL_OPEN;
        rc_data_counters.count(EV_TAIL_OPEN);
        hdr.ip.total_len = hdr.ip.total_len - 16w16;
        hdr.udp.dst_port = UDP_ROCE_PORT;
        hdr.udp.len = hdr.udp.len - 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setInvalid();
        ig_tm.ucast_egress_port = m.rnic_port;
    }
    action a_final_data_bind() {
        m.cur_cls = 8w3; m.verdict = 6w22; m.event = EV_BIND;
        bit<8> rv_occ_enq = occ_inc_ra.execute(m.ctx);
        rc_data_counters.count(EV_BIND);
        ig_tm.ucast_egress_port = m.fifo_port;
    }
    action a_final_data_pre_more() {
        m.cur_cls = 8w4; m.verdict = 6w22; m.event = EV_FIFO_ENQ;
        bit<8> rv_occ_enq = occ_inc_ra.execute(m.ctx);
        rc_data_counters.count(EV_FIFO_ENQ);
        ig_tm.ucast_egress_port = m.fifo_port;
    }
    action a_final_data_gap() {
        m.cur_cls = 8w5; m.verdict = 6w22; m.event = EV_FIFO_ENQ;
        bit<8> rv_occ_enq = occ_inc_ra.execute(m.ctx);
        rc_data_counters.count(EV_GAP);
        ig_tm.ucast_egress_port = m.fifo_port;
    }
    action a_final_data_dup() {
        m.cur_cls = 8w6; m.verdict = 6w1; m.event = EV_DUP;
        rc_data_counters.count(EV_DUP);
        ig_dprsr.drop_ctl = 3w1;
    }
    action a_final_data_old() {
        m.cur_cls = 8w7; m.verdict = 6w1; m.event = EV_OLD;
        rc_data_counters.count(EV_OLD);
        ig_dprsr.drop_ctl = 3w1;
    }
    action a_final_data_bad() {
        m.cur_cls = 8w8; m.verdict = 6w1; m.event = EV_TAG_REJECT;
        rc_data_counters.count(EV_TAG_REJECT);
        ig_dprsr.drop_ctl = 3w1;
    }

    table t_cursor_classify {
        key = {
            m.old_owner_state : ternary;
            m.is_tail         : ternary;
            m.owner_state     : ternary;
            m.is_succ         : ternary;
            m.old_cur_state   : ternary;
            m.scratch_hi      : ternary;
            m.scratch_lo      : ternary;
            m.from_fifo       : ternary;
        }
        actions = {
            a_final_data_inorder; a_final_data_inorder_release;
            a_final_data_tail; a_final_data_bind;
            a_final_data_pre_more; a_final_data_gap; a_final_data_dup;
            a_final_data_old; a_final_data_bad;
        }
        const entries = {
            (ST_CLAIMED, 1w1, _, _, _, _, _, _) : a_final_data_tail();
            (ST_PREOPEN, 1w1, _, _, _, _, _, _) : a_final_data_tail();
            (_, 1w0, ST_PREOPEN, 1w1, ST_CLAIMED, _, _, _)
                : a_final_data_bind();
            (ST_PREOPEN, 1w0, ST_PREOPEN, 1w1, ST_PREOPEN, _, _, _)
                : a_final_data_pre_more();
            (ST_OPEN, 1w0, ST_OPEN, 1w0, ST_OPEN, 8w0, 16w0, 1w0)
                : a_final_data_inorder();
            (ST_OPEN, 1w0, ST_OPEN, 1w0, ST_OPEN, 8w0, 16w0, 1w1)
                : a_final_data_inorder_release();
            (ST_OPEN, 1w0, ST_OPEN, 1w0, ST_OPEN, 8w0xFF, 16w0xFFFF, _)
                : a_final_data_dup();
            (ST_OPEN, 1w0, ST_OPEN, 1w0, ST_OPEN, 8w0x00 &&& 8w0x80, _, _)
                : a_final_data_gap();
            (ST_OPEN, 1w0, ST_OPEN, 1w0, ST_OPEN, _, _, _)
                : a_final_data_old();
        }
        size = 16;
        default_action = a_final_data_bad();
    }

    action a_src_delta(bit<8> boundary_u_hi, bit<16> boundary_u_lo) {
        /* T2NA SALU cannot subtract action data directly.  Copy the CP
         * parameters to metadata; the keyless math table below subtracts
         * metadata, which is a legal SALU operand source. */
        m.src_u_hi = boundary_u_hi;
        m.src_u_lo = boundary_u_lo;
        m.src_cls = 8w4;
        m.end_flag = 1w0;
    }
    table t_src_delta {
        key = { m.ctx : exact; }
        actions = { a_src_delta; }
        size = CONTEXT_COUNT;
        default_action = a_src_delta(8w0, 16w0);
    }
    action a_src_delta_math() {
        bit<24> d = hdr.bth.psn - (m.src_u_hi ++ m.src_u_lo);
        m.scratch_hi = d[23:16];
        m.scratch_lo = d[15:0];
        m.delta_sign = d[23:23];
    }
    table t_src_delta_math {
        actions = { a_src_delta_math; }
        default_action = a_src_delta_math();
        size = 1;
    }
    table t_src_delta_class {
        key = { m.scratch_hi : ternary; m.scratch_lo : ternary; }
        actions = { a_delta_zero; a_delta_dup; a_delta_gap; a_delta_old; }
        const entries = {
            (8w0, 16w0)                         : a_delta_zero();
            (8w0xFF, 16w0xFFFF)                 : a_delta_dup();
            (8w0x00 &&& 8w0x80, _)              : a_delta_gap();
            (8w0x80 &&& 8w0x80, _)              : a_delta_old();
        }
        size = 8;
        default_action = a_delta_old();
    }

    action a_src_left(bit<8> boundary_b_hi, bit<16> boundary_b_lo) {
        m.src_b_hi = boundary_b_hi;
        m.src_b_lo = boundary_b_lo;
    }
    table t_src_left {
        key = { m.ctx : exact; }
        actions = { a_src_left; }
        size = CONTEXT_COUNT;
        default_action = a_src_left(8w0, 16w0);
    }
    action a_src_left_math() {
        bit<24> d = (m.src_b_hi ++ m.src_b_lo) - hdr.bth.psn;
        m.scratch_hi = d[23:16];
        m.scratch_lo = d[15:0];
        m.left_sign = d[23:23];
    }
    table t_src_left_math {
        actions = { a_src_left_math; }
        default_action = a_src_left_math();
        size = 1;
    }
    table t_src_left_class {
        key = { m.scratch_hi : ternary; m.scratch_lo : ternary; }
        actions = { a_left_zero; a_left_nonneg; a_left_old; }
        const entries = {
            (8w0, 16w0)            : a_left_zero();
            (8w0x80 &&& 8w0x80, _) : a_left_old();
        }
        size = 4;
        default_action = a_left_nonneg();
    }

    action a_src_set_cls(bit<8> cls) { m.src_cls = cls; }
    table t_src_tail {
        key = { m.rv_gk[31:24] : exact; m.delta_zero : exact; }
        actions = { a_src_set_cls; }
        const entries = { (GK_ACTIVE, 1w1) : a_src_set_cls(8w1); }
        size = 4;
        default_action = a_src_set_cls(8w4);
    }
    table t_src_end {
        key = { m.rv_gk[31:24] : exact; m.src_cls : exact; m.left_zero : exact; }
        actions = { a_src_set_cls; a_tag_noop; }
        const entries = { (GK_ACTIVE, 8w4, 1w1) : a_src_set_cls(8w2); }
        size = 8;
        default_action = a_tag_noop();
    }
    table t_src_in_window {
        key = {
            m.rv_gk[31:24] : exact; m.src_cls : exact;
            m.delta_sign : exact; m.left_sign : exact;
        }
        actions = { a_src_set_cls; a_tag_noop; }
        const entries = {
            (GK_ACTIVE, 8w4, 1w0, 1w0) : a_src_set_cls(8w2);
            (GK_ACTIVE, 8w4, 1w0, 1w1) : a_src_set_cls(8w3);
        }
        size = 8;
        default_action = a_tag_noop();
    }
    action a_src_end_flag() { m.end_flag = 1w1; }
    table t_src_end_flag {
        key = { m.src_cls : exact; m.left_zero : exact; }
        actions = { a_src_end_flag; a_tag_noop; }
        const entries = { (8w2, 1w1) : a_src_end_flag(); }
        size = 4;
        default_action = a_tag_noop();
    }

    /* Small per-category outcome tables.  Every action has one constant
     * verdict/event and touches only the port needed by that outcome. */
    action a_marker_first() {
        rc_marker_counters.count(EV_FENCE_FIRST);
        ig_tm.ucast_egress_port = m.recirc_port;
    }
    action a_marker_retry() {
        rc_marker_counters.count(EV_FENCE_RETRY);
        ig_tm.ucast_egress_port = m.recirc_port;
    }
    action a_marker_drain() {
        rc_marker_counters.count(EV_FENCE_DRAINED);
        ig_tm.ucast_egress_port = m.cpu_port;
    }
    action a_marker_bad() {
        rc_marker_counters.count(EV_MARKER_BAD);
        ig_dprsr.drop_ctl = 3w1;
    }
    table t_cls_marker {
        key = { m.marker_kick : exact; m.marker_post : exact;
                m.marker_rv_fence : exact; m.marker_fence_write : exact; }
        actions = { a_marker_first; a_marker_retry; a_marker_drain; a_marker_bad; }
        const entries = {
            /* Classify from the peeked fence state before the fence CAS.
             * The selected CAS is IDLE->ARMED for a kick or
             * ARMED->DRAIN for a post-marker when occupancy is zero. */
            (1w1, 1w0, FENCE_IDLE, 1w1)  : a_marker_first();
            (1w0, 1w1, FENCE_ARMED, 1w1) : a_marker_drain();
            (1w0, 1w1, FENCE_ARMED, 1w0) : a_marker_retry();
        }
        size = 16;
        default_action = a_marker_bad();
    }

    action a_ctrl_grant_ok() { m.verdict = 6w11; m.event = EV_GRANT_ALLOC; rc_counters.count(EV_GRANT_ALLOC); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_grant_deny() { m.verdict = 6w11; m.event = EV_GRANT_DENY; rc_counters.count(EV_GRANT_DENY); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_claim_ok() { m.verdict = 6w11; m.event = EV_CLAIM_OK; rc_counters.count(EV_CLAIM_OK); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_nack() { m.verdict = 6w11; m.event = EV_NACK; rc_counters.count(EV_NACK); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_pool_deny() { m.verdict = 6w11; m.event = EV_POOL_DENY; rc_counters.count(EV_POOL_DENY); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_return() { m.verdict = 6w11; m.event = EV_RETURN_UNUSED; rc_counters.count(EV_RETURN_UNUSED); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_retire() { m.verdict = 6w11; m.event = EV_RETIRE; rc_counters.count(EV_RETIRE); ig_tm.ucast_egress_port = m.cpu_port; }
    action a_ctrl_reject() { m.verdict = 6w1; m.event = EV_CLAIM_REJECT; rc_counters.count(EV_CLAIM_REJECT); ig_dprsr.drop_ctl = 3w1; }
    table t_cls_dst_ctrl {
        /*
         * Match alloc_eq OR grant_eq without an apply-block OR feeding an
         * exact key: install the two mutually authorizing ternary cases.
         */
        key = {
            m.subtype            : exact;
            m.owner_state        : exact;
            m.alloc_eq           : ternary;
            m.grant_eq           : ternary;
        }
        actions = {
            a_ctrl_grant_ok; a_ctrl_grant_deny; a_ctrl_claim_ok;
            a_ctrl_nack; a_ctrl_pool_deny; a_ctrl_return;
            a_ctrl_retire; a_ctrl_reject;
        }
        const entries = {
            /* alloc_eq OR grant_eq, represented by disjoint ternary cases. */
            (CTRL_REQUEST, ST_GRANTED, 1w1, 1w0)         : a_ctrl_grant_ok();
            (CTRL_REQUEST, ST_GRANTED, 1w0, 1w1)         : a_ctrl_grant_ok();
            (CTRL_REQUEST, ST_GRANTED, 1w1, 1w1)         : a_ctrl_grant_ok();
            (CTRL_REQUEST, ST_GRANTED, 1w0, 1w0)         : a_ctrl_grant_deny();

            (CTRL_SPEND_CLAIM, ST_CLAIMED, _, _)         : a_ctrl_claim_ok();
            (CTRL_SPEND_CLAIM, ST_FREE, 1w0, 1w0)        : a_ctrl_nack();
            (CTRL_SPEND_CLAIM, ST_GRANTED, 1w1, 1w1)     : a_ctrl_pool_deny();
            (CTRL_SPEND_CLAIM, ST_GRANTED, 1w0, 1w1)     : a_ctrl_pool_deny();

            (CTRL_RETURN_UNUSED, ST_FREE, _, _)          : a_ctrl_return();
            (CTRL_CLEAR_ACK, ST_FREE, _, _)              : a_ctrl_retire();
        }
        size = 64;
        default_action = a_ctrl_reject();
    }
    action a_ctrl_from_agent() {
        m.verdict = 6w12; m.event = EV_GK_EVT; m.out_port = m.peer_port;
        rc_src_counters.count(EV_GK_EVT);
        ig_tm.ucast_egress_port = m.peer_port;
    }
    action a_ctrl_to_agent() {
        m.verdict = 6w11; m.event = EV_CTRL_CPU; m.out_port = m.cpu_port;
        rc_src_counters.count(EV_CTRL_CPU);
        ig_tm.ucast_egress_port = m.cpu_port;
    }
    table t_cls_src_ctrl {
        key = { m.from_cpu : exact; }
        actions = { a_ctrl_from_agent; a_ctrl_to_agent; }
        const entries = { 1w1 : a_ctrl_from_agent(); }
        size = 2;
        default_action = a_ctrl_to_agent();
    }

    action a_data_inorder() { m.verdict = 6w20; m.event = EV_IN_ORDER; m.out_port = m.rnic_port; }
    action a_data_tail() { m.verdict = 6w20; m.event = EV_TAIL_OPEN; m.out_port = m.rnic_port; }
    action a_data_bind() { m.verdict = 6w22; m.event = EV_BIND; m.out_port = m.fifo_port; }
    action a_data_enq() { m.verdict = 6w22; m.event = EV_FIFO_ENQ; m.out_port = m.fifo_port; }
    action a_data_gap() { m.verdict = 6w22; m.event = EV_GAP; m.out_port = m.fifo_port; }
    action a_data_dup() { m.verdict = 6w1; m.event = EV_DUP; m.out_port = 0; }
    action a_data_old() { m.verdict = 6w1; m.event = EV_OLD; m.out_port = 0; }
    action a_data_bad() { m.verdict = 6w1; m.event = EV_TAG_REJECT; m.out_port = 0; }
    table t_cls_dst_data {
        key = { m.cur_cls : exact; }
        actions = {
            a_data_inorder; a_data_tail; a_data_bind; a_data_enq;
            a_data_gap; a_data_dup; a_data_old; a_data_bad;
        }
        const entries = {
            8w1 : a_data_inorder();
            8w2 : a_data_tail();
            8w3 : a_data_bind();
            8w4 : a_data_enq();
            8w5 : a_data_gap();
            8w6 : a_data_dup();
            8w7 : a_data_old();
        }
        size = 16;
        default_action = a_data_bad();
    }

    /* RC_DATA packet-rewrite stages use table action data / SALU output, not
     * 24-bit metadata operands.  Writing boundary_psn must also write old_path
     * because T2NA packs those 32 bits into one rewrite container. */
    action a_rcdata_policy_paths(bit<8> path_new) {
        hdr.rc_data.new_path = path_new;
    }
    table t_rcdata_policy_paths {
        key = { m.ctx : exact; }
        actions = { a_rcdata_policy_paths; }
        default_action = a_rcdata_policy_paths(8w0);
        size = CONTEXT_COUNT;
    }

    action a_rcdata_policy_u(bit<8> path_old, bit<24> boundary_u) {
        hdr.rc_data.old_path = path_old;
        hdr.rc_data.boundary_psn = boundary_u;
    }
    table t_rcdata_policy_u {
        key = { m.ctx : exact; }
        actions = { a_rcdata_policy_u; }
        default_action = a_rcdata_policy_u(8w0, 24w0);
        size = CONTEXT_COUNT;
    }

    action a_rcdata_nonce_prepare() {
        m.rc_nonce_hi_word =
            (bit<32>) (m.rv_gk[23:16] ++ 24w0);
    }
    table t_rcdata_nonce_prepare {
        actions = { a_rcdata_nonce_prepare; }
        default_action = a_rcdata_nonce_prepare();
        size = 1;
    }
    action a_rcdata_const_lo() {
        hdr.rc_data.reserved = 16w0;
    }
    action a_rcdata_nonce_lo() {
        hdr.rc_data.nonce[15:0] = m.rv_gk[15:0];
    }
    action a_rcdata_const_hi(bit<16> expected_cost) {
        hdr.rc_data.committed_cost = expected_cost;
        hdr.rc_data.epoch = 16w1;
    }
    action a_rcdata_nonce_hi() {
        hdr.rc_data.nonce[23:16] = m.rc_nonce_hi_word[31:24];
    }
    table t_rcdata_const_lo {
        actions = { a_rcdata_const_lo; }
        default_action = a_rcdata_const_lo();
        size = 1;
    }
    table t_rcdata_nonce_lo {
        actions = { a_rcdata_nonce_lo; }
        default_action = a_rcdata_nonce_lo();
        size = 1;
    }
    table t_rcdata_const_hi {
        key = { m.ctx : exact; }
        actions = { a_rcdata_const_hi; }
        default_action = a_rcdata_const_hi(16w7);
        size = CONTEXT_COUNT;
    }
    table t_rcdata_nonce_hi {
        actions = { a_rcdata_nonce_hi; }
        default_action = a_rcdata_nonce_hi();
        size = 1;
    }

    action a_rcdata_tail_tag() {
        hdr.rc_data.version = 4w1;
        hdr.rc_data.opcode = OP_TAIL[3:0];
        hdr.rc_data.eflags = 8w0;
    }
    action a_rcdata_succ_tag_const() {
        hdr.rc_data.version = 4w1;
        hdr.rc_data.opcode = OP_REROUTED[3:0];
        hdr.rc_data.eflags = 8w0;
    }
    action a_rcdata_succ_end() {
        hdr.rc_data.eflags[0:0] = m.end_flag;
    }
    action a_rcdata_tag_noop() { }
    table t_rcdata_src {
        key = { m.src_cls : exact; }
        actions = { a_rcdata_tail_tag; a_rcdata_succ_tag_const; a_rcdata_tag_noop; }
        const entries = {
            8w1 : a_rcdata_tail_tag();
            8w2 : a_rcdata_succ_tag_const();
        }
        size = 8;
        default_action = a_rcdata_tag_noop();
    }
    table t_rcdata_succ_end {
        key = { m.src_cls : exact; m.end_flag : exact; }
        actions = { a_rcdata_succ_end; a_rcdata_tag_noop; }
        const entries = {
            (8w2, 1w1) : a_rcdata_succ_end();
        }
        size = 4;
        default_action = a_rcdata_tag_noop();
    }

    action a_src_tail() {
        m.verdict = 6w30; m.event = EV_ENCAP; m.out_port = m.old_port;
        rc_src_counters.count(EV_ENCAP);
        hdr.ip.total_len = hdr.ip.total_len + 16w16;
        hdr.udp.dst_port = UDP_RCDATA;
        hdr.udp.len = hdr.udp.len + 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setValid();
        ig_tm.ucast_egress_port = m.old_port;
    }
    action a_src_succ() {
        m.verdict = 6w31; m.event = EV_ENCAP; m.out_port = m.new_port;
        rc_src_counters.count(EV_ENCAP);
        hdr.ip.total_len = hdr.ip.total_len + 16w16;
        hdr.udp.dst_port = UDP_RCDATA;
        hdr.udp.len = hdr.udp.len + 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setValid();
        ig_tm.ucast_egress_port = m.new_port;
    }
    action a_src_hold() {
        m.verdict = 6w23; m.event = EV_GK_HOLD; m.out_port = m.hold_port;
        rc_src_counters.count(EV_GK_HOLD);
        ig_tm.ucast_egress_port = m.hold_port;
    }
    action a_src_bypass() {
        m.verdict = 6w13; m.event = EV_BYPASS; m.out_port = m.old_port;
        rc_src_counters.count(EV_BYPASS);
        ig_tm.ucast_egress_port = m.old_port;
    }
    table t_cls_src_plain {
        key = { m.src_cls : exact; }
        actions = { a_src_tail; a_src_succ; a_src_hold; a_src_bypass; }
        const entries = {
            8w1 : a_src_tail();
            8w2 : a_src_succ();
            8w3 : a_src_hold();
        }
        size = 8;
        default_action = a_src_bypass();
    }
    action a_dst_bypass() {
        m.verdict = 6w14; m.event = EV_BYPASS; m.out_port = m.rnic_port;
        rc_counters.count(EV_BYPASS);
        ig_tm.ucast_egress_port = m.rnic_port;
    }
    table t_cls_dst_plain {
        actions = { a_dst_bypass; }
        default_action = a_dst_bypass();
        size = 1;
    }
    action a_src_tagged_bad() {
        m.verdict = 6w1; m.event = EV_TAG_REJECT; m.out_port = 0;
        rc_src_counters.count(EV_TAG_REJECT);
        ig_dprsr.drop_ctl = 3w1;
    }
    table t_cls_src_tagged {
        actions = { a_src_tagged_bad; }
        default_action = a_src_tagged_bad();
        size = 1;
    }


    /* One late commit table.  phv23 used four dependent tables here
     * (IP length, UDP length, RC_DATA validity and dispatch).  Even after the
     * critical path had been reduced to 16 tables, those four tables and their
     * counter/header-rewrite attachments were the only unplaced objects.  Keep
     * the verdict-to-rewrite/forward/drop decision in a single lookup. */
    action a_commit_drop() {
        rc_counters.count(m.event);
        ig_dprsr.drop_ctl = 3w1;
    }
    action a_commit_drop_default() {
        ig_dprsr.drop_ctl = 3w1;
    }
    action a_commit_forward() {
        rc_counters.count(m.event);
        ig_tm.ucast_egress_port = m.out_port;
    }
    action a_commit_strip() {
        rc_counters.count(m.event);
        hdr.ip.total_len = hdr.ip.total_len - 16w16;
        hdr.udp.dst_port = UDP_ROCE_PORT;
        hdr.udp.len = hdr.udp.len - 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setInvalid();
        ig_tm.ucast_egress_port = m.out_port;
    }
    action a_commit_encap() {
        rc_counters.count(m.event);
        hdr.ip.total_len = hdr.ip.total_len + 16w16;
        hdr.udp.dst_port = UDP_RCDATA;
        hdr.udp.len = hdr.udp.len + 16w16;
        hdr.udp.checksum = 16w0;
        hdr.rc_data.setValid();
        ig_tm.ucast_egress_port = m.out_port;
    }
    table t_commit {
        key = { m.verdict : exact; }
        actions = {
            a_commit_drop;
            a_commit_drop_default;
            a_commit_forward;
            a_commit_strip;
            a_commit_encap;
        }
        const entries = {
            6w0  : a_commit_drop();
            6w1  : a_commit_drop();
            6w10 : a_commit_forward();
            6w11 : a_commit_forward();
            6w12 : a_commit_forward();
            6w13 : a_commit_forward();
            6w14 : a_commit_forward();
            6w20 : a_commit_strip();
            6w22 : a_commit_forward();
            6w23 : a_commit_forward();
            6w30 : a_commit_encap();
            6w31 : a_commit_encap();
        }
        size = 64;
        default_action = a_commit_drop_default();
    }

    action a_gk_peek() {
        m.rv_gk = gk_peek_ra.execute(m.ctx);
    }
    table t_gk_peek {
        actions = { a_gk_peek; }
        default_action = a_gk_peek();
        size = 1;
    }

    /* Gatekeeper one-transition wrappers (one compare in each CAS). */
    action a_gk_request() {
        m.gk_expected = (bit<32>) (GK_IDLE ++ 24w0);
        m.gk_new = (bit<32>) (GK_REQ_PENDING ++ 24w0);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_grant() {
        m.gk_expected = (bit<32>) (GK_REQ_PENDING ++ 24w0);
        m.gk_new = (bit<32>) (GK_GRANTED ++ m.grant);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_claim() {
        m.gk_expected = (bit<32>) (GK_GRANTED ++ m.grant);
        m.gk_new = (bit<32>) (GK_CLAIM_PENDING ++ m.grant);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_ack() {
        m.gk_expected = (bit<32>) (GK_CLAIM_PENDING ++ m.grant);
        m.gk_new = (bit<32>) (GK_ACTIVE ++ m.grant);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_nack() {
        m.gk_expected = (bit<32>) (GK_CLAIM_PENDING ++ m.grant);
        m.gk_new = 32w0;
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_clear() {
        m.gk_expected = (bit<32>) (GK_ACTIVE ++ m.grant);
        m.gk_new = (bit<32>) (GK_CLOSE_PENDING ++ m.grant);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_clear_ack() {
        m.gk_expected = (bit<32>) (GK_CLOSE_PENDING ++ m.grant);
        m.gk_new = (bit<32>) (GK_WAIT_DONE ++ m.grant);
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_done() {
        m.gk_expected = (bit<32>) (GK_WAIT_DONE ++ m.grant);
        m.gk_new = 32w0;
        m.rv_gk = gk_cas_ra.execute(m.ctx);
    }
    action a_gk_skip_ctrl() { m.rv_gk = gk_peek_ra.execute(m.ctx); }
    action a_gk_ctrl_noop() { }
    table t_gk_ctrl2 {
        key = { m.subtype : exact; }
        actions = {
            a_gk_request; a_gk_grant; a_gk_claim; a_gk_ack; a_gk_nack;
            a_gk_clear; a_gk_clear_ack; a_gk_done; a_gk_skip_ctrl;
            a_gk_ctrl_noop;
        }
        const entries = {
            CTRL_REQUEST       : a_gk_request();
            CTRL_GRANT         : a_gk_grant();
            CTRL_SPEND_CLAIM   : a_gk_claim();
            CTRL_SPEND_ACK     : a_gk_ack();
            CTRL_SPEND_NACK    : a_gk_nack();
            CTRL_CLEAR         : a_gk_clear();
            CTRL_CLEAR_ACK     : a_gk_clear_ack();
            CTRL_CLEAR_DONE    : a_gk_done();
        }
        size = 16;
        default_action = a_gk_ctrl_noop();
    }

    apply {
        t_role.apply();

        m.is_control = 1w0;
        m.is_rcdata = 1w0;
        m.is_marker = 1w0;
        m.from_cpu = 1w0;
        if (ig_intr.ingress_port == m.cpu_port) {
            m.from_cpu = 1w1;
        }

        if (hdr.rc_control.isValid()) {
            m.is_control = 1w1;
            m.subtype = hdr.rc_control.subtype;
            m.grant = hdr.rc_control.grant;
            m.q_req = hdr.rc_control.queue_tokens[7:0];
            m.h_req = hdr.rc_control.holding_credits;
            m.ctrl_old_path = hdr.rc_control.old_path;
            m.ctrl_new_path = hdr.rc_control.new_path;
            m.ctrl_cost = hdr.rc_control.committed_cost;
            m.ctrl_u = hdr.rc_control.boundary_start;
            m.ctrl_b = hdr.rc_control.boundary_end;
        }
        if (m.is_control == 1w1) {
            m.boundary_hi_word =
                (bit<32>) (1w1 ++ 7w0 ++ hdr.rc_control.boundary_start);
            m.boundary_lo_word =
                (bit<32>) (8w0 ++ hdr.rc_control.boundary_end);
        }
        if (hdr.rc_data.isValid()) {
            m.is_rcdata = 1w1;
            m.opcode = 4w0 ++ hdr.rc_data.opcode;
            m.end_flag = hdr.rc_data.eflags[0:0];
            m.grant = hdr.rc_data.nonce;
        }
        if (hdr.marker.isValid()) {
            m.is_marker = 1w1;
            m.hit = 1w1;
            m.ctx = hdr.marker.ctx;
            m.marker_kick = m.from_cpu;
            m.marker_post = 1w0;
            m.marker_fence_write = 1w0;
            if (ig_intr.ingress_port == m.recirc_port) {
                m.marker_post = 1w1;
            }

            /* Drain markers do not need context/path tables.  Resolve their
             * short occ -> fence -> classify -> commit chain before the main
             * packet graph so they cannot extend the RC_DATA critical path. */
            t_occ_marker.apply();
            t_fence_marker.apply();
            t_cls_marker.apply();
            ig_tm.bypass_egress = 1w1;
            exit;
        }

        if (m.is_control == 1w1) {
            t_context_ctrl.apply();
        } else {
            t_context_data.apply();
        }
        if (m.hit == 1w1) {
            t_paths.apply();
            m.from_fifo = 1w0;
            if (ig_intr.ingress_port == m.fifo_port) {
                m.from_fifo = 1w1;
            }
        }

        if (m.hit == 1w1) {
            /* Every successful branch below is terminal. Setting bypass here
             * and exiting from each specialized outcome prevents the compiler
             * from adding anti-next-table edges into classifiers that belong
             * only to other role/packet classes. */
            ig_tm.bypass_egress = 1w1;

            /* Resolve the old ordered cursor immediately after context/path
             * lookup so this stateful read can run in parallel with boundary
             * classification and owner reads.  The later CAS still happens after
             * boundary/owner have selected the transition. */
            m.span_ok = 1w1;
            m.pool_ok = 1w0;
            m.grant_eq = 1w0;
            m.bundle_eq = 1w1;
            m.path_ok = 1w1;
            m.cap_ok = 1w0;
            m.context_ok = 1w1;
            m.clear_ready = 1w0;
            m.req_valid = 1w0;
            m.grant_en = 1w0;


            if (m.is_marker == 1w0) {
                if (m.is_control == 1w1) {
                    if (m.role == ROLE_DST) {
                        /* Stateless guards are split into math + narrow TCAM
                         * tables.  Ledger peek/derive happens before any owner
                         * CAS, so REQUEST admission sees aggregate q/h mass and
                         * CLAIM sees the current FIFO-pool generation. */
                        t_control_cap.apply();
                        t_control_span_math.apply();
                        t_control_span.apply();
                        t_control_bundle_math.apply();
                        t_control_bundle.apply();
                        t_control_path_math.apply();
                        t_control_path.apply();
                        // RETURN_UNUSED has no boundary/path digest; it is
                        // authorized by owner state, grant equality and the
                        // CP-configured bundle used by the ledger CAS.
                        if (m.subtype != CTRL_RETURN_UNUSED) {
                            t_control_context.apply();
                        }
                        t_clear_occ_peek.apply();
                        t_clear_fence_peek.apply();
                        t_clear_guard.apply();

                        t_ledger_peek.apply();
                        m.pool_ok = 1w0;
                        m.q_full = 1w1;
                        m.h_full = 1w1;
                        m.req_valid = 1w0;
                        t_ledger_math.apply();
                        t_ledger_pack.apply();
                        if (m.subtype == CTRL_REQUEST &&
                            (m.q_cfg == 8w0 || m.h_cfg == 16w0 ||
                             m.context_ok == 1w0)) {
                            m.req_valid = 1w0;
                        }
                        m.grant_en = 1w0;
                        if (m.subtype == CTRL_REQUEST && m.req_valid == 1w1) {
                            m.grant_en = 1w1;
                        }
                        t_grant.apply();
                        t_boundary_state.apply();
                        t_boundary_guard.apply();
                        if (m.is_control == 1w1 &&
                            m.subtype == CTRL_SPEND_CLAIM &&
                            m.rv_boundary_hi == 32w0 &&
                            m.context_ok == 1w1 &&
                            m.pool_ok == 1w1) {
                            m.boundary_arm = 1w1;
                        }
                        t_boundary_low.apply();
                        t_boundary_hi_commit.apply();
                        t_boundary_unpack.apply();
                        t_owner_peek.apply();
                        if ((bit<24>) m.rv_owner[23:0] == (bit<24>) m.grant[23:0]) {
                            m.grant_eq = 1w1;
                        }
                        t_owner_commit.apply();
                        if (m.owner_attempt == 1w0) {
                            m.owner_state = m.old_owner_state;
                            m.rv_owner = (bit<32>)
                                (m.old_owner_state ++
                                 (bit<24>) m.grant[23:0]);
                            m.owner_written = 1w0;
                            m.owner_code = 8w0;
                        } else if (m.rv_owner == m.owner_expected) {
                            m.owner_written = 1w1;
                            if (m.is_control == 1w0) {
                                m.owner_state = ST_OPEN;
                                m.rv_owner = m.owner_new;
                                m.owner_code = 8w6;
                            } else if (m.subtype == CTRL_REQUEST) {
                                m.owner_state = ST_GRANTED;
                                m.rv_owner = m.owner_new;
                                m.owner_code = 8w1;
                            } else if (m.subtype == CTRL_SPEND_CLAIM &&
                                       m.context_ok == 1w1) {
                                m.owner_state = ST_CLAIMED;
                                m.rv_owner = m.owner_new;
                                m.owner_code = 8w2;
                            } else if (m.subtype == CTRL_SPEND_CLAIM) {
                                m.owner_state = ST_FREE;
                                m.rv_owner = 32w0;
                                m.owner_code = 8w5;
                            } else if (m.subtype == CTRL_RETURN_UNUSED) {
                                m.owner_state = ST_FREE;
                                m.rv_owner = 32w0;
                                m.owner_code = 8w3;
                            } else {
                                m.owner_state = ST_FREE;
                                m.rv_owner = 32w0;
                                m.owner_code = 8w4;
                            }
                        } else {
                            m.owner_state = (bit<8>) m.rv_owner[31:24];
                            m.owner_written = 1w0;
                            m.owner_code = 8w0;
                        }
                        t_ledger_commit.apply();
                        t_fence_state.apply();
                        t_cursor_setup.apply();
                        t_cursor_state.apply();
                    } else if (m.role == ROLE_SRC) {
                        t_gk_ctrl2.apply();
                    }
                } else {
                    if (m.role == ROLE_DST) {
                        if (m.is_rcdata == 1w1) {
                            m.is_tail = 1w0;
                            m.is_succ = 1w0;
                            m.delta_zero = 1w1; m.delta_dup = 1w0;
                            m.delta_sign = 1w0;
                            m.left_zero = 1w1; m.left_sign = 1w0;
                            m.boundaries_valid = 1w0;
                            m.context_ok = 1w1;
                            m.pool_ok = 1w1;
                            m.clear_ready = 1w0;
                            m.cur_cls = 8w8;

                            t_boundary_state.apply();
                            t_boundary_guard.apply();
                            if (m.is_control == 1w1 &&
                                m.subtype == CTRL_SPEND_CLAIM &&
                                m.rv_boundary_hi == 32w0 &&
                                m.context_ok == 1w1 &&
                                m.pool_ok == 1w1) {
                                m.boundary_arm = 1w1;
                            }
                            t_boundary_low.apply();
                            t_boundary_hi_commit.apply();
                            t_boundary_unpack.apply();
                            t_tag_relative_wide.apply();
                            t_owner_peek.apply();
                            if ((bit<24>) m.rv_owner[23:0] == (bit<24>) m.grant[23:0]) {
                                m.grant_eq = 1w1;
                            }
                            t_tag_class.apply();
                            t_owner_commit.apply();
                        if (m.owner_attempt == 1w0) {
                                m.owner_state = m.old_owner_state;
                                m.rv_owner = (bit<32>)
                                    (m.old_owner_state ++
                                     (bit<24>) m.grant[23:0]);
                                m.owner_written = 1w0;
                                m.owner_code = 8w0;
                            } else if (m.rv_owner == m.owner_expected) {
                                m.owner_written = 1w1;
                                if (m.is_control == 1w0) {
                                    m.owner_state = ST_OPEN;
                                    m.rv_owner = m.owner_new;
                                    m.owner_code = 8w6;
                                } else if (m.subtype == CTRL_REQUEST) {
                                    m.owner_state = ST_GRANTED;
                                    m.rv_owner = m.owner_new;
                                    m.owner_code = 8w1;
                                } else if (m.subtype == CTRL_SPEND_CLAIM &&
                                           m.context_ok == 1w1) {
                                    m.owner_state = ST_CLAIMED;
                                    m.rv_owner = m.owner_new;
                                    m.owner_code = 8w2;
                                } else if (m.subtype == CTRL_SPEND_CLAIM) {
                                    m.owner_state = ST_FREE;
                                    m.rv_owner = 32w0;
                                    m.owner_code = 8w5;
                                } else if (m.subtype == CTRL_RETURN_UNUSED) {
                                    m.owner_state = ST_FREE;
                                    m.rv_owner = 32w0;
                                    m.owner_code = 8w3;
                                } else {
                                    m.owner_state = ST_FREE;
                                    m.rv_owner = 32w0;
                                    m.owner_code = 8w4;
                                }
                            } else {
                                m.owner_state = (bit<8>) m.rv_owner[31:24];
                                m.owner_written = 1w0;
                                m.owner_code = 8w0;
                            }

                            t_cursor_setup.apply();
                            t_cursor_state.apply();
                            t_cursor_delta_wide.apply();
                            t_cursor_classify.apply();
                            exit;

                        }
                    } else if (m.role == ROLE_SRC) {
                        if (m.is_rcdata == 1w0) {
                            t_gk_peek.apply();
                            t_src_delta.apply();
                            t_src_delta_math.apply();
                            t_src_delta_class.apply();
                            t_src_left.apply();
                            t_src_left_math.apply();
                            t_src_left_class.apply();
                            t_src_tail.apply();
                            t_src_end.apply();
                            t_src_in_window.apply();
                            t_src_end_flag.apply();
                            t_rcdata_policy_paths.apply();
                            t_rcdata_policy_u.apply();
                            t_rcdata_nonce_prepare.apply();
                            t_rcdata_const_lo.apply();
                            t_rcdata_nonce_lo.apply();
                            t_rcdata_const_hi.apply();
                            t_rcdata_nonce_hi.apply();
                            t_rcdata_src.apply();
                            t_rcdata_succ_end.apply();
                            exit;
                        }
                    }
                }
            }
        }

        if (m.hit == 1w1) {
            if (m.is_control == 1w1) {
                if (m.role == ROLE_DST) {
                    /* A successful drain marker has returned fence to IDLE
                     * and only runs when occupancy is zero.  No late per-CLEAR
                     * stateful table is needed here. */
                    m.alloc_hi = 1w0;
                    m.alloc_lo = 1w0;
                    m.alloc_eq = 1w0;
                    if ((bit<8>) m.rv_owner[23:16] == (bit<8>) m.rv_grant[23:16]) {
                        m.alloc_hi = 1w1;
                    }
                    if ((bit<16>) m.rv_owner[15:0] == (bit<16>) m.rv_grant[15:0]) {
                        m.alloc_lo = 1w1;
                    }
                    m.alloc_eq = m.alloc_hi & m.alloc_lo;
                    t_cls_dst_ctrl.apply();
                    exit;
                } else if (m.role == ROLE_SRC) {
                    t_cls_src_ctrl.apply();
                    exit;
                }
            } else if (m.role == ROLE_DST) {
                if (m.is_rcdata == 1w1) {
                    /* Already terminal-exited after t_cursor_classify. */
                } else {
                    t_cls_dst_plain.apply();
                    exit;
                }
            } else if (m.role == ROLE_SRC) {
                if (m.is_rcdata == 1w1) {
                    t_cls_src_tagged.apply();
                    exit;
                }
                /* Plain source data already terminal-exited at t_rcdata_src. */
            }
        }
        ig_tm.bypass_egress = 1w1;
    }


}

Pipeline(RcIngressParser(), RcIngress(), RcIngressDeparser(),
         RcEgressParser(), RcEgress(), RcEgressDeparser()) pipe;
Switch(pipe) main;
