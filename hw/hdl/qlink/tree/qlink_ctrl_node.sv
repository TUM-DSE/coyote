/**
 * QLink controller node (hw/hdl/qlink/tree/).
 *
 * A follower qlink_port on one lane (its hub's LVDS) plus the controller's
 * record handling: a launch row emits this round's SYN, its payload seeded by
 * (round, src) so every controller's syndrome differs; arrivals (START,
 * CTL_ANN, FRM) are header-decoded into the port; a latched FRM is kept in
 * the frame register (frame, its round, truncated flag). Time and phase come
 * only from the hub (START, CTL_ANN); FRM arrival times keep the lock.
 * A launch is acked only when the LVDS is free (tx_ready), so a burst's
 * records go out one link occupancy apart -- the hub's T_REC.
 * The table RAM is provided by the instantiator (data one cycle after *_ra).
 * Portable: plain logic.
 */
`timescale 1ns/1ps
module qlink_ctrl_node import qlink_pkg::*; import qlink_tree_pkg::*; #(
    parameter int T_REC = 17     // burst spacing latched here; also the CTL_ANN deadline margin (ann_fits)
)(
    input  logic         clk, rstn, clr,

    input  logic         sched_en, cal_valid,
    input  logic [15:0]  round_cycles, cal_d, fault_syn_n,
    input  logic [7:0]   win, prog_len,

    output logic [7:0]   tx_ra, rx_ra, cf_ra,
    input  logic [63:0]  tx_rd, rx_rd, cf_rd,

    input  logic         rx_valid,      // a record from the hub (deframed)
    input  logic [511:0] rx_data,
    input  logic         tx_ready,      // the LVDS can take a record now
    output logic         tx_v,          // this round's SYN, to the hub
    output logic [511:0] tx_data,

    output logic [31:0]  round,
    output logic [15:0]  tick,
    output logic         running,
    output logic [7:0]   cur_phase,
    output logic [63:0]  frame,         // frame register: last latched FRM
    output logic [31:0]  frame_round,
    output logic         frame_trunc,
    output logic         frame_v,       // pulse: the frame register was just updated
    output logic [N_PC*32-1:0] pc       // port counters (order: qlink_tree_pkg)
);
    logic        new_round, launch_req, ctl_ok, lat_valid, start_tx_req, ann_tx_req;
    logic [1:0]  l_rtype, lat_rtype;
    logic [7:0]  l_src, l_dst;
    logic [3:0]  l_seq, l_count;

    wire  [PAYLOAD_BITS-1:0] d_payload = rx_data[64 +: PAYLOAD_BITS];

    qlink_port #(.T_REC(T_REC)) port (
        .clk, .rstn, .clr, .sched_en, .master(1'b0), .round_cycles, .win, .prog_len,
        .start_lead(8'd0), .ann_lead(8'd0), .fault_syn_n, .fault_frm_n(16'd0),
        .cal_valid, .cal_d, .start_req(1'b0),
        .tx_ra, .tx_rd, .rx_ra, .rx_rd, .cf_ra, .cf_rd,
        .round, .tick, .new_round, .running, .cur_phase, .prev_phase(), .phase_start(),
        .pend_v(), .pend_phase(), .pend_r0(), .phase_sw(), .barrier(), .exp_mask(),
        .launch_req, .l_rtype, .l_src, .l_dst, .l_line(), .l_lane(), .l_seq, .l_count,
        .launch_ack(launch_req && tx_ready), .ctl_ok, .start_tx_req, .start_tx_ack(1'b0),
        .ann_tx_req, .ann_tx_ack(1'b0), .ann_phase(), .ann_r0(),
        .arr_valid(rx_valid), .arr_type(rx_data[3:0]), .arr_flags(rx_data[7:4]),
        .arr_src(rx_data[15:8]), .arr_dst(rx_data[23:16]), .arr_phase(rx_data[31:24]),
        .arr_round(rx_data[63:32]), .arr_payload(d_payload),
        .lat_valid, .lat_rtype, .lat_line(), .lat_lane(), .lat_fwd(), .rx_lane(),
        .c_launch(pc[0*32 +: 32]), .c_late(pc[1*32 +: 32]), .c_latch(pc[2*32 +: 32]),
        .c_unsched(pc[3*32 +: 32]), .c_hdr_bad(pc[4*32 +: 32]), .c_row_miss(pc[5*32 +: 32]),
        .c_cal_stale(pc[6*32 +: 32]), .c_dropped(pc[7*32 +: 32]), .c_phase_sw(pc[8*32 +: 32]),
        .c_start_rx(pc[9*32 +: 32]), .c_slip(pc[10*32 +: 32]), .c_skip(pc[11*32 +: 32]),
        .c_lock_err(pc[12*32 +: 32]), .c_resync(pc[13*32 +: 32]), .c_phase_late(pc[14*32 +: 32]));

    // SYN on its launch row (a controller's table launches nothing else).
    assign tx_v    = launch_req && tx_ready && l_rtype == RT_SYN;
    assign tx_data = mk_rec(TYPE_SYN, (l_seq == l_count - 4'd1) ? FLAG_LAST : 4'h0,
                            l_src, l_dst, cur_phase, round,
                            syn_payload(round ^ {l_src, 24'd0}, l_seq, l_count));

    always_ff @(posedge clk) begin
        if (!rstn || !sched_en) begin
            frame <= '0; frame_round <= '0; frame_trunc <= 1'b0; frame_v <= 1'b0;
        end else begin
            frame_v <= lat_valid && lat_rtype == RT_FRM;
            if (lat_valid && lat_rtype == RT_FRM) begin
                frame       <= d_payload[63:0];
                frame_round <= rx_data[63:32];
                frame_trunc <= |(rx_data[7:4] & FLAG_TRUNC);
            end
        end
    end
endmodule
