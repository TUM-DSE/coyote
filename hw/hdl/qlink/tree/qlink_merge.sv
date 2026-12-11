/**
 * Hub per-line record store (hw/hdl/qlink/tree/).
 *
 * One 64-B register per line. On a latch event the controller's record is
 * captured and zero-padded to 64 B (bits at/above bytes*8 forced 0). On a
 * launch event the stored record for that line is driven out; an empty line
 * emits idle and NEVER reads a neighbour (no shifting). All lines clear on
 * new_round. A capture is registered and written one cycle later (keeps the
 * port's window/header check off the store's write path), so a line is
 * readable from the second cycle after its latch -- timetables relaunch far
 * later. Launch is combinational on the stored contents, and new_round
 * suppresses a coincident launch and drops a capture still in flight (clear
 * wins). Carries record bytes only -- no header/CRC interpretation.
 *
 * Portable: plain logic. NLINE must cover the line numbers in use.
 */
`timescale 1ns/1ps
module qlink_merge import qlink_tree_pkg::*; #(
    parameter int NLINE = 16
)(
    input  logic         clk,
    input  logic         rstn,
    input  logic         new_round,

    // latch (capture) event -- registered
    input  logic         lat_v,
    input  logic [9:0]   lat_line,
    input  logic [15:0]  lat_bytes,
    input  logic [511:0] lat_data,

    // launch (emit) event -- combinational
    input  logic         l_v,
    input  logic [9:0]   l_line,
    output logic         o_v,
    output logic [511:0] o_data,
    output logic [15:0]  o_bytes,
    output logic         o_idle
);
    logic [511:0] store [NLINE];
    logic         valid [NLINE];


    // Bounded indices: a line >= NLINE is out of range. Writes are dropped and
    // reads return a defined idle (never an out-of-bounds X), so an oversized
    // line number is safe in sim and in synthesis.
    wire        lat_ok = (int'(lat_line) < NLINE);
    wire        l_ok   = (int'(l_line)   < NLINE);
    wire [9:0]  l_sel  = l_ok ? l_line : 10'd0;

    // capture stage: zero-pad past the length, write next cycle
    logic         w_v;
    logic [9:0]   w_line;
    logic [511:0] w_data;
    always_ff @(posedge clk) begin
        w_v    <= rstn && !new_round && lat_v && lat_ok;
        w_line <= lat_line;
        w_data <= lat_data & byte_mask(lat_bytes);
    end

    always_ff @(posedge clk) begin
        if (!rstn || new_round) begin
            for (int i = 0; i < NLINE; i++) valid[i] <= 1'b0;
        end else if (w_v) begin
            store[w_line] <= w_data;
            valid[w_line] <= 1'b1;
        end
    end

    assign o_v     = l_v && l_ok && valid[l_sel] && !new_round;
    assign o_idle  = l_v && (!l_ok || !valid[l_sel] || new_round);
    assign o_data  = store[l_sel];
    assign o_bytes = 16'd64;
endmodule
