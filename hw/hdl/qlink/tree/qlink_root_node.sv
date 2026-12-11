/**
 * QLink root node (hw/hdl/qlink/tree/).
 *
 * The master qlink_port over NLANE hub lanes plus qlink_root (ring, barrier,
 * frames). Arrivals are muxed by the lane the RX walker waits on, as in the
 * hub. One TX stream: a scheduled FRM on its row's lane (frame and truncated
 * flag of the row's line, ROUND = the last closed barrier), otherwise, in a
 * gap, START or the round's CTL_ANN broadcast on every lane (tx_bcast).
 * A launch is acked only when its lane is free (tx_ready); a broadcast waits
 * for every lane. T_REC = the hubs' burst spacing (one uplink slot).
 * The table RAM is provided by the instantiator (data one cycle after *_ra).
 * Portable: plain logic.
 */
`timescale 1ns/1ps
module qlink_root_node import qlink_pkg::*; import qlink_round_pkg::*; import qlink_tree_pkg::*; #(
    parameter int NLANE = 1,     // hub lanes 0..NLANE-1
    parameter int NL    = 8,     // ring lines
    parameter int R     = 4,     // ring depth (rounds)
    parameter int W     = 1,     // rounds per window descriptor
    parameter int T_REC = 17     // burst spacing latched here; also the CTL_ANN deadline margin (ann_fits)
)(
    input  logic         clk, rstn, clr,

    input  logic         sched_en, start_req, cal_valid,
    input  logic [15:0]  round_cycles, cal_d,
    input  logic [7:0]   win, prog_len, start_lead, ann_lead,

    output logic [7:0]   tx_ra, rx_ra, cf_ra,
    input  logic [63:0]  tx_rd, rx_rd, cf_rd,

    input  logic [NLANE-1:0]        rx_valid,   // records from the hubs (deframed)
    input  logic [NLANE-1:0][511:0] rx_data,

    input  logic [NLANE-1:0]        tx_ready,   // lane can take a record now
    output logic         tx_v,
    output logic         tx_bcast,     // CTL on every lane
    output logic [4:0]   tx_lane,      // the FRM's lane when !tx_bcast
    output logic [511:0] tx_data,

    output logic [31:0]  round,
    output logic [15:0]  tick,
    output logic         running,
    output logic [7:0]   cur_phase,
    output logic [N_PC*32-1:0] pc,      // port counters (order: qlink_tree_pkg)
    output logic [N_RC*32-1:0] rc       // ring counters (order: qlink_tree_pkg)
);
    localparam logic [31:0] LANES = (32'd1 << NLANE) - 32'd1;

    logic        new_round, barrier, launch_req, ctl_ok, start_tx_req, ann_tx_req;
    logic        lat_valid, pend_v, frm_trunc, l_ack, sel_l, sel_s, sel_a;
    logic [1:0]  l_rtype, lat_rtype;
    logic [4:0]  rx_lane;
    logic [7:0]  l_src, l_dst, prev_phase, pend_phase, ann_phase;
    logic [9:0]  l_line, lat_line;
    logic [31:0] phase_start, pend_r0, ann_r0, exp_mask, frm_round;
    logic [63:0] frm_frame;

    wire         sel_ok = rx_lane < 5'(NLANE);
    wire         a_v    = sel_ok && rx_valid[rx_lane];
    wire [511:0] a_d    = sel_ok ? rx_data[rx_lane] : '0;
    wire [PAYLOAD_BITS-1:0] a_pl = a_d[64 +: PAYLOAD_BITS];

    qlink_port #(.LANE_EN(LANES), .T_REC(T_REC)) port (
        .clk, .rstn, .clr, .sched_en, .master(1'b1), .round_cycles, .win, .prog_len,
        .start_lead, .ann_lead, .fault_syn_n(16'd0), .fault_frm_n(16'd0),
        .cal_valid, .cal_d, .start_req,
        .tx_ra, .tx_rd, .rx_ra, .rx_rd, .cf_ra, .cf_rd,
        .round, .tick, .new_round, .running, .cur_phase, .prev_phase, .phase_start,
        .pend_v, .pend_phase, .pend_r0, .phase_sw(), .barrier, .exp_mask,
        .launch_req, .l_rtype, .l_src, .l_dst, .l_line, .l_lane(tx_lane), .l_seq(), .l_count(),
        .launch_ack(l_ack), .ctl_ok, .start_tx_req, .start_tx_ack(sel_s),
        .ann_tx_req, .ann_tx_ack(sel_a), .ann_phase, .ann_r0,
        .arr_valid(a_v), .arr_type(a_d[3:0]), .arr_flags(a_d[7:4]), .arr_src(a_d[15:8]),
        .arr_dst(a_d[23:16]), .arr_phase(a_d[31:24]), .arr_round(a_d[63:32]),
        .arr_payload(a_pl),
        .lat_valid, .lat_rtype, .lat_line, .lat_lane(), .lat_fwd(), .rx_lane,
        .c_launch(pc[0*32 +: 32]), .c_late(pc[1*32 +: 32]), .c_latch(pc[2*32 +: 32]),
        .c_unsched(pc[3*32 +: 32]), .c_hdr_bad(pc[4*32 +: 32]), .c_row_miss(pc[5*32 +: 32]),
        .c_cal_stale(pc[6*32 +: 32]), .c_dropped(pc[7*32 +: 32]), .c_phase_sw(pc[8*32 +: 32]),
        .c_start_rx(pc[9*32 +: 32]), .c_slip(pc[10*32 +: 32]), .c_skip(pc[11*32 +: 32]),
        .c_lock_err(pc[12*32 +: 32]), .c_resync(pc[13*32 +: 32]), .c_phase_late(pc[14*32 +: 32]));

    qlink_root #(.NL(NL), .R(R), .W(W)) ring (
        .clk, .rstn, .clr, .sched_en, .round,
        .lat_syn(lat_valid && lat_rtype == RT_SYN), .lat_line, .lat_round(a_d[63:32]),
        .lat_flags(a_d[7:4]), .lat_events(a_pl[63:0]),
        .barrier, .exp_mask,
        .frm_line(l_line), .frm_frame, .frm_trunc, .frm_round,
        .c_rounds(rc[0*32 +: 32]), .c_erased(rc[1*32 +: 32]), .c_complete(rc[2*32 +: 32]),
        .c_stale(rc[3*32 +: 32]), .c_flagged(rc[4*32 +: 32]), .c_late(rc[5*32 +: 32]),
        .win_v(), .win_r0(), .win_erased());

    // Phase in force for a round: the FRM of r0-1 still belongs to the old one.
    wire [7:0] frm_phase = round_geq(frm_round, phase_start) ? cur_phase : prev_phase;

    assign l_ack = launch_req && tx_lane < 5'(NLANE) && tx_ready[tx_lane];
    assign sel_l = l_ack && l_rtype == RT_FRM;
    assign sel_s = !launch_req && start_tx_req && ctl_ok && &tx_ready;
    assign sel_a = !launch_req && !sel_s && ann_tx_req && ctl_ok && &tx_ready;

    assign tx_v     = sel_l || sel_s || sel_a;
    assign tx_bcast = sel_s || sel_a;
    assign tx_data  =
        sel_l ? mk_rec(TYPE_FRM, frm_trunc ? FLAG_TRUNC : 4'h0, l_src, l_dst, frm_phase,
                       frm_round, {352'd0, frm_frame}) :
        sel_s ? mk_rec(TYPE_CTL, CTL_START, 8'd0, 8'd0, 8'd0, round, start_pl(pend_r0, round, tick)) :
                mk_rec(TYPE_CTL, CTL_ANN,   8'd0, 8'd0, 8'd0, round, ann_pl(ann_phase, ann_r0));
endmodule
