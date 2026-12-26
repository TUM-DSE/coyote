/**
 * This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
 *
 * MIT Licence
 * Copyright (c) 2026, Systems Group, ETH Zurich
 * All rights reserved.
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy
 * of this software and associated documentation files (the "Software"), to deal
 * in the Software without restriction, including without limitation the rights
 * to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
 * copies of the Software, and to permit persons to whom the Software is
 * furnished to do so, subject to the following conditions:
 *
 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.
 *
 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

`timescale 1ns / 1ps

/**
 * AXI4 burst front end of the R5 request window (512-bit host width). A host write
 * burst (INCR) is split into single-beat writes on the window's host port, one beat
 * at a time; beat i of a burst of awsize bytes per beat is at the start address
 * aligned down to that size plus i * size, so a narrow burst (a 64 B line as 4 x 16 B
 * beats, for example) lands at the right offsets. Each beat's strobes select its
 * bytes; the window assembles beats from such pieces. The window accepts an address
 * and its data together, so both are presented together, and the next beat waits for
 * the window's response to the previous one. The burst response is OKAY, or the
 * first beat response that is not OKAY. The window has no read path: every read
 * burst returns its beats with DECERR, so a host read does not hang.
 */
module r5_request_window_axi #(
    parameter integer ID_BITS = 6
) (
    input  logic aclk,
    input  logic aresetn,

    input  logic [ID_BITS-1:0] s_axi_awid,
    input  logic [31:0]        s_axi_awaddr,
    input  logic [7:0]         s_axi_awlen,
    input  logic [2:0]         s_axi_awsize = 3'd6,
    input  logic               s_axi_awvalid,
    output logic               s_axi_awready,
    input  logic [511:0]       s_axi_wdata,
    input  logic [63:0]        s_axi_wstrb,
    input  logic               s_axi_wvalid,
    output logic               s_axi_wready,
    output logic [ID_BITS-1:0] s_axi_bid,
    output logic [1:0]         s_axi_bresp,
    output logic               s_axi_bvalid,
    input  logic               s_axi_bready,

    input  logic [ID_BITS-1:0] s_axi_arid,
    input  logic [7:0]         s_axi_arlen,
    input  logic               s_axi_arvalid,
    output logic               s_axi_arready,
    output logic [ID_BITS-1:0] s_axi_rid,
    output logic [511:0]       s_axi_rdata,
    output logic [1:0]         s_axi_rresp,
    output logic               s_axi_rlast,
    output logic               s_axi_rvalid,
    input  logic               s_axi_rready,

    // Window host port (single-beat AXI4-Lite style writes, 512-bit data).
    output logic [31:0]        win_awaddr,
    output logic               win_awvalid,
    input  logic               win_awready,
    output logic [511:0]       win_wdata,
    output logic [63:0]        win_wstrb,
    output logic               win_wvalid,
    input  logic               win_wready,
    input  logic [1:0]         win_bresp,
    input  logic               win_bvalid,
    output logic               win_bready
);
    localparam logic [1:0] RESP_OKAY = 2'b00;
    localparam logic [1:0] RESP_DECERR = 2'b11;

    typedef enum logic [1:0] {S_ADDR, S_DATA, S_WAIT_B, S_RESP} state_t;

    state_t state;
    logic [ID_BITS-1:0] id;
    logic [31:0] addr;
    logic [31:0] size;
    logic [8:0] beats_left;
    logic [1:0] resp;

    assign s_axi_awready = state == S_ADDR;
    assign win_awvalid = state == S_DATA && s_axi_wvalid;
    assign win_wvalid = win_awvalid;
    assign win_awaddr = addr;
    assign win_wdata = s_axi_wdata;
    assign win_wstrb = s_axi_wstrb;
    assign s_axi_wready = state == S_DATA && win_awready && win_wready;
    assign win_bready = state == S_WAIT_B;
    assign s_axi_bvalid = state == S_RESP;
    assign s_axi_bid = id;
    assign s_axi_bresp = resp;

    // Read path: one DECERR beat per requested beat.
    logic rd_busy;
    logic [8:0] rd_left;
    logic [ID_BITS-1:0] rd_id;
    assign s_axi_arready = !rd_busy;
    assign s_axi_rvalid = rd_busy;
    assign s_axi_rid = rd_id;
    assign s_axi_rdata = '0;
    assign s_axi_rresp = RESP_DECERR;
    assign s_axi_rlast = rd_left == 9'd1;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            rd_busy <= 1'b0;
            rd_left <= '0;
            rd_id <= '0;
        end else if (!rd_busy) begin
            if (s_axi_arvalid) begin
                rd_busy <= 1'b1;
                rd_id <= s_axi_arid;
                rd_left <= 9'(s_axi_arlen) + 9'd1;
            end
        end else if (s_axi_rready) begin
            rd_left <= rd_left - 9'd1;
            if (rd_left == 9'd1) rd_busy <= 1'b0;
        end
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state <= S_ADDR;
            id <= '0;
            addr <= '0;
            size <= 32'd64;
            beats_left <= '0;
            resp <= RESP_OKAY;
        end else begin
            case (state)
                S_ADDR: begin
                    if (s_axi_awvalid) begin
                        id <= s_axi_awid;
                        addr <= s_axi_awaddr;
                        size <= 32'd1 << (s_axi_awsize > 3'd6 ? 3'd6 : s_axi_awsize);
                        beats_left <= 9'(s_axi_awlen) + 9'd1;
                        resp <= RESP_OKAY;
                        state <= S_DATA;
                    end
                end
                S_DATA: begin
                    if (s_axi_wready) state <= S_WAIT_B;
                end
                S_WAIT_B: begin
                    if (win_bvalid) begin
                        if (resp == RESP_OKAY) resp <= win_bresp;
                        addr <= (addr & ~(size - 32'd1)) + size;
                        beats_left <= beats_left - 9'd1;
                        state <= beats_left == 9'd1 ? S_RESP : S_DATA;
                    end
                end
                S_RESP: begin
                    if (s_axi_bready) state <= S_ADDR;
                end
                default: state <= S_ADDR;
            endcase
        end
    end
endmodule
