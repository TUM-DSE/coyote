// tb_qlink_port_lane -- unit check of qlink_port's additive lane/fwd output
// assigns. The outputs are combinational on the walker row registers, so we
// force those registers and read the outputs directly (white-box). The LANE_EN
// filter's lane-0 default is covered by the regression suite; multi-lane accept
// is covered by tb_qlink_hub. Here we only prove the new assigns track the row.
`timescale 1ns/1ps
module tb_qlink_port_lane;
    import qlink_pkg::*;
    import qlink_round_pkg::*;
    `include "tb_util.svh"

    logic clk=0, rstn=0, clr=0;
    logic        sched_en=0, master=0, start_req=0, cal_valid=0;
    logic [15:0] round_cycles=0, cal_d=0, fault_syn_n=0, fault_frm_n=0;
    logic [7:0]  win=0, prog_len=0, start_lead=0, ann_lead=0;
    logic [7:0]  tx_ra, rx_ra, cf_ra;
    logic [63:0] tx_rd=0, rx_rd=0, cf_rd=0;
    logic [31:0] round;  logic [15:0] tick;  logic new_round, running;
    logic [7:0]  cur_phase, prev_phase;  logic [31:0] phase_start;
    logic        pend_v;  logic [7:0] pend_phase;  logic [31:0] pend_r0;
    logic        phase_sw, barrier;  logic [31:0] exp_mask;
    logic        launch_req;  logic [1:0] l_rtype;  logic [7:0] l_src, l_dst;
    logic [9:0]  l_line;  logic [4:0] l_lane;  logic [3:0] l_seq, l_count;
    logic        launch_ack=0, ctl_ok, start_tx_req, start_tx_ack=0;
    logic        ann_tx_req, ann_tx_ack=0;  logic [7:0] ann_phase;  logic [31:0] ann_r0;
    logic        arr_valid=0;  logic [3:0] arr_type=0, arr_flags=0;
    logic [7:0]  arr_src=0, arr_dst=0, arr_phase=0;  logic [31:0] arr_round=0;
    logic [PAYLOAD_BITS-1:0] arr_payload=0;
    logic        lat_valid;  logic [1:0] lat_rtype;  logic [9:0] lat_line;
    logic [4:0]  lat_lane, rx_lane;  logic lat_fwd;
    logic [31:0] c_launch, c_late, c_latch, c_unsched, c_hdr_bad, c_row_miss,
                 c_cal_stale, c_dropped, c_phase_sw, c_start_rx, c_slip, c_skip,
                 c_lock_err, c_resync, c_phase_late;

    qlink_port #(.LANE_EN(32'h0000_0003)) dut (.*);

    function automatic logic [63:0] trow(input int tk, input bit rx, input int rt,
            input int src, input int dst, input int burst, input int line,
            input int lane, input bit fwd);
        return 64'(tk) | (64'(lane)<<16) | (64'(rx)<<21) | (64'(rt)<<22)
             | (64'(src)<<24) | (64'(dst)<<32) | (64'(burst)<<40)
             | (64'(line)<<42) | (64'(fwd)<<52);
    endfunction

    initial begin
        #1;
        // launch output: l_lane tracks the TX walker row's lane field
        force dut.tw_row = trow(16, 0, 0, 2, 0, 0, 5, 1, 0);  // lane 1
        #1 check_u32("l_lane follows tw_row lane 1", {27'd0, l_lane}, 32'd1);
        force dut.tw_row = trow(16, 0, 0, 2, 0, 0, 5, 7, 0);  // lane 7
        #1 check_u32("l_lane follows tw_row lane 7", {27'd0, l_lane}, 32'd7);
        release dut.tw_row;

        // latch outputs: lat_lane/rx_lane track lane, lat_fwd tracks the fwd bit
        force dut.rw_row = trow(16, 1, 0, 7, 9, 0, 3, 0, 1);  // lane 0, fwd=1
        #1 check_u32("lat_lane follows rw_row lane 0", {27'd0, lat_lane}, 32'd0);
        check_u32("rx_lane follows rw_row lane 0",  {27'd0, rx_lane}, 32'd0);
        check    ("lat_fwd set when row fwd=1",     lat_fwd, 1'b1);
        force dut.rw_row = trow(16, 1, 0, 7, 9, 0, 3, 4, 0);  // lane 4, fwd=0
        #1 check_u32("rx_lane tracks lane 4 (not hardwired 0)", {27'd0, rx_lane}, 32'd4);
        check    ("lat_fwd clear when row fwd=0",   lat_fwd, 1'b0);
        release dut.rw_row;

        tb_finish("tb_qlink_port_lane");
    end
endmodule
