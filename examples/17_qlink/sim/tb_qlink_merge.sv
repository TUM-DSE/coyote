// tb_qlink_merge -- hub per-line 64-B store: zero-pad, emit, idle-on-empty,
// never-shift, same-cycle read-old, new_round clear, capture written one cycle
// later (readable from the second cycle; a capture in flight at new_round is dropped).
`timescale 1ns/1ps
module tb_qlink_merge;
    `include "tb_util.svh"

    localparam int NLINE = 16;
    logic         clk = 0, rstn, new_round;
    logic         lat_v;  logic [9:0] lat_line;  logic [15:0] lat_bytes;  logic [511:0] lat_data;
    logic         l_v;    logic [9:0] l_line;
    logic         o_v, o_idle;  logic [511:0] o_data;  logic [15:0] o_bytes;

    qlink_merge #(.NLINE(NLINE)) dut (.*);

    always #5 clk = ~clk;

    function automatic logic [511:0] pad(input logic [511:0] d, input int nb);
        logic [511:0] mask;
        if (nb >= 64) mask = '1; else mask = (512'd1 << (nb*8)) - 512'd1;
        return d & mask;
    endfunction

    task automatic do_reset;
        rstn=0; new_round=0; lat_v=0; l_v=0; lat_line=0; lat_bytes=0; lat_data=0; l_line=0;
        repeat (3) @(posedge clk); rstn=1; @(posedge clk);
    endtask

    task automatic latch(input [9:0] ln, input [15:0] nb, input [511:0] d);
        @(negedge clk); lat_v=1; lat_line=ln; lat_bytes=nb; lat_data=d;
        @(posedge clk); @(negedge clk) lat_v=0;
    endtask

    logic        o_v_at    [NLINE];
    logic        o_idle_at [NLINE];
    logic [511:0] o_data_at[NLINE];
    task automatic launch(input [9:0] ln);
        @(negedge clk); l_v=1; l_line=ln; #1;
        o_v_at[ln]=o_v; o_idle_at[ln]=o_idle; o_data_at[ln]=o_data;
        @(negedge clk) l_v=0;
    endtask

    logic [511:0] d0,d1,d2,d4;
    logic [511:0] o_data_same_cycle;
    logic         o_idle_on_clear;
    initial begin
        d0 = {16{32'hD0D0_0000}} | 512'h11;   // line 0, 20 B
        d1 = {16{32'hD1D1_AAAA}} | 512'h22;   // line 1, 64 B (full, no padding)
        d2 = {16{32'hD2D2_FFFF}} | 512'h33;   // line 2, 0 B (all zeroed)
        d4 = {16{32'hD4D4_0000}} | 512'h44;   // line 4, 30 B

        do_reset();
        latch(10'd0, 16'd20, d0);
        latch(10'd1, 16'd64, d1);
        latch(10'd2, 16'd0,  d2);
        latch(10'd4, 16'd30, d4);
        // line 3 intentionally never latched (the hole)

        launch(10'd0); launch(10'd1); launch(10'd2); launch(10'd3); launch(10'd4);

        check("line0 emits",                 o_v_at[0], 1'b1);
        check("line0 data",                 (o_data_at[0] === pad(d0,20)), 1'b1);
        check("line1 full 64B kept",        (o_data_at[1] === d1), 1'b1);
        check("line2 0B zero-padded",       (o_data_at[2] === 512'd0), 1'b1);
        check("line3 idle (the hole)",       o_idle_at[3], 1'b1);
        check("line3 does not emit",         o_v_at[3], 1'b0);
        check("line4 own data after hole",  (o_data_at[4] === pad(d4,30)), 1'b1);

        // same-cycle latch(new) + launch(line0): launch reads the OLD stored value
        @(negedge clk);
        lat_v=1; lat_line=10'd0; lat_bytes=16'd20; lat_data=~d0;
        l_v=1; l_line=10'd0; new_round=0;
        #1; o_data_same_cycle = o_data;
        @(posedge clk); @(negedge clk) begin lat_v=0; l_v=0; end
        check("same-cycle launch reads old value", (o_data_same_cycle === pad(d0,20)), 1'b1);

        // new_round coincident with a launch of a valid line -> idle (clear wins)
        @(negedge clk);
        new_round=1; l_v=1; l_line=10'd0;
        #1; o_idle_on_clear = o_idle;
        @(posedge clk); @(negedge clk) begin new_round=0; l_v=0; end
        check("new_round clears under launch", o_idle_on_clear, 1'b1);

        // out-of-range line (NLINE=16, launch line 16): defined idle, never X
        @(negedge clk);
        l_v=1; l_line=10'd16; new_round=0; #1;
        check("OOB line does not emit", o_v,    1'b0);
        check("OOB line reads idle",    o_idle, 1'b1);
        @(negedge clk) l_v=0;

        // capture pipeline: a line is written one cycle after its latch edge
        @(negedge clk); lat_v=1; lat_line=10'd6; lat_bytes=16'd64; lat_data=d0;
        @(negedge clk); lat_v=0; l_v=1; l_line=10'd6; #1;
        check("1 cycle after latch: not yet readable", o_idle, 1'b1);
        @(negedge clk); #1;
        check("2 cycles after latch: readable", o_v && o_data === d0, 1'b1);
        @(negedge clk) l_v=0;

        // a capture still in flight when the round wraps is dropped, not
        // written into the new round
        @(negedge clk); lat_v=1; lat_line=10'd5; lat_bytes=16'd64; lat_data=d0;
        @(negedge clk); lat_v=0; new_round=1;
        @(negedge clk); new_round=0; l_v=1; l_line=10'd5; #1;
        check("capture in flight at new_round: dropped", o_idle, 1'b1);
        @(negedge clk) l_v=0;

        // a latch in the very cycle of new_round belongs to the old round: dropped
        @(negedge clk); lat_v=1; lat_line=10'd4; lat_bytes=16'd64; lat_data=d0; new_round=1;
        @(negedge clk); lat_v=0; new_round=0;
        @(negedge clk); l_v=1; l_line=10'd4; #1;
        check("latch coincident with new_round: dropped", o_idle, 1'b1);
        @(negedge clk) l_v=0;

        tb_finish("tb_qlink_merge");
    end

    initial begin #100000 $display("  FAIL TIMEOUT tb_qlink_merge"); $finish; end
endmodule
