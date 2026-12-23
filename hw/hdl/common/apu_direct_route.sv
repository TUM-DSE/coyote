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

import lynxTypes::*;

/**
 * Routes the direct control window to the vFPGA user control ports.
 *
 * The window mirrors the shell control map (axi_main): vFPGA i's user window
 * is at USER_BASE + i * REGION_STRIDE + USER_OFFSET and is USER_BYTES long.
 * Only these windows are reachable; any other address gets DECERR here, so the
 * direct window cannot reach shell, vFPGA configuration or TLB registers. The
 * vFPGA sees the offset inside its window, as through the dynamic crossbar.
 *
 * One read and one write are routed at a time (the crossing in front carries
 * one of each). Requests pass combinationally; the response select is held
 * from the request.
 */
module apu_direct_route #(
    parameter integer               N_PORTS       = 1,
    parameter logic [63:0]          USER_BASE     = 64'h10_0000,
    parameter logic [63:0]          REGION_STRIDE = 64'h4_0000,
    parameter logic [63:0]          USER_OFFSET   = 64'h2_0000,
    parameter logic [63:0]          USER_BYTES    = 64'h1_0000
) (
    input  logic    aclk,
    input  logic    aresetn,

    AXI4L.s         s_axi,
    AXI4L.m         m_axi [N_PORTS]
);

localparam integer SEL_BITS = (N_PORTS > 1) ? $clog2(N_PORTS) : 1;
localparam logic [1:0] RESP_DECERR = 2'b11;

// Decode: port index and hit for an address.
function automatic logic [SEL_BITS:0] decode(input logic [63:0] addr);
    logic [63:0] rel, idx;
    if (addr < USER_BASE) return '0;
    rel = addr - USER_BASE;
    idx = rel / REGION_STRIDE;
    if (idx >= N_PORTS) return '0;
    if ((rel % REGION_STRIDE) < USER_OFFSET) return '0;
    if ((rel % REGION_STRIDE) - USER_OFFSET >= USER_BYTES) return '0;
    return {SEL_BITS'(idx), 1'b1};
endfunction

// Unpack the interface array so it can be indexed by a variable.
logic [N_PORTS-1:0]                 m_arready, m_awready, m_wready;
logic [N_PORTS-1:0]                 m_rvalid, m_bvalid;
logic [N_PORTS-1:0][AXIL_DATA_BITS-1:0] m_rdata;
logic [N_PORTS-1:0][1:0]            m_rresp, m_bresp;

// ---------------------------------------------------------------------------
// Reads
// ---------------------------------------------------------------------------
logic [SEL_BITS:0]      ar_dec;
logic                   ar_hit;
logic [SEL_BITS-1:0]    ar_sel;
logic                   rd_busy;          // a routed read waits for R
logic [SEL_BITS-1:0]    rd_sel;
logic                   rd_err;           // DECERR response pending

assign ar_dec = s_axi.arvalid ? decode(s_axi.araddr) : '0;
assign ar_hit = ar_dec[0];
assign ar_sel = ar_dec[SEL_BITS:1];

assign s_axi.arready = !rd_busy && !rd_err && (ar_hit ? m_arready[ar_sel] : 1'b1);

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        rd_busy <= 1'b0;
        rd_err  <= 1'b0;
    end else begin
        if (s_axi.arvalid && s_axi.arready) begin
            rd_busy <= ar_hit;
            rd_err  <= !ar_hit;
            rd_sel  <= ar_sel;
        end
        if (s_axi.rvalid && s_axi.rready) begin
            rd_busy <= 1'b0;
            rd_err  <= 1'b0;
        end
    end
end

assign s_axi.rvalid = rd_err || (rd_busy && m_rvalid[rd_sel]);
assign s_axi.rdata  = rd_err ? '0 : m_rdata[rd_sel];
assign s_axi.rresp  = rd_err ? RESP_DECERR : m_rresp[rd_sel];

// ---------------------------------------------------------------------------
// Writes (AW and W arrive together from the crossing)
// ---------------------------------------------------------------------------
logic [SEL_BITS:0]      aw_dec;
logic                   aw_hit;
logic [SEL_BITS-1:0]    aw_sel;
logic                   wr_busy;
logic [SEL_BITS-1:0]    wr_sel;
logic                   wr_err;
logic                   aw_taken, w_taken;    // halves of the routed write accepted

assign aw_dec = (s_axi.awvalid || s_axi.wvalid) ? decode(s_axi.awaddr) : '0;
assign aw_hit = aw_dec[0];
assign aw_sel = aw_dec[SEL_BITS:1];

// A write to no window is accepted (AW and W together) and answered DECERR.
assign s_axi.awready = !wr_busy && !wr_err && !aw_taken && (aw_hit ? m_awready[aw_sel] : s_axi.wvalid);
assign s_axi.wready  = !wr_busy && !wr_err && !w_taken  && (aw_hit ? m_wready[aw_sel]  : s_axi.awvalid);

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        wr_busy  <= 1'b0;
        wr_err   <= 1'b0;
        aw_taken <= 1'b0;
        w_taken  <= 1'b0;
    end else begin
        if (!wr_busy && !wr_err) begin
            if (s_axi.awvalid && s_axi.awready) aw_taken <= 1'b1;
            if (s_axi.wvalid && s_axi.wready)   w_taken  <= 1'b1;
            if ((aw_taken || (s_axi.awvalid && s_axi.awready)) &&
                (w_taken  || (s_axi.wvalid  && s_axi.wready))) begin
                wr_busy  <= aw_hit;
                wr_err   <= !aw_hit;
                wr_sel   <= aw_sel;
                aw_taken <= 1'b0;
                w_taken  <= 1'b0;
            end
        end
        if (s_axi.bvalid && s_axi.bready) begin
            wr_busy <= 1'b0;
            wr_err  <= 1'b0;
        end
    end
end

assign s_axi.bvalid = wr_err || (wr_busy && m_bvalid[wr_sel]);
assign s_axi.bresp  = wr_err ? RESP_DECERR : m_bresp[wr_sel];

// ---------------------------------------------------------------------------
// Ports
// ---------------------------------------------------------------------------
for (genvar i = 0; i < N_PORTS; i++) begin : ports
    assign m_axi[i].araddr   = s_axi.araddr & (USER_BYTES - 1);
    assign m_axi[i].arprot   = s_axi.arprot;
    assign m_axi[i].arqos    = 4'b0;
    assign m_axi[i].arregion = 4'b0;
    assign m_axi[i].arvalid  = s_axi.arvalid && ar_hit && (ar_sel == i) && !rd_busy && !rd_err;
    assign m_arready[i]      = m_axi[i].arready;

    assign m_rvalid[i]       = m_axi[i].rvalid;
    assign m_rdata[i]        = m_axi[i].rdata;
    assign m_rresp[i]        = m_axi[i].rresp;
    assign m_axi[i].rready   = rd_busy && (rd_sel == i) && s_axi.rready;

    assign m_axi[i].awaddr   = s_axi.awaddr & (USER_BYTES - 1);
    assign m_axi[i].awprot   = s_axi.awprot;
    assign m_axi[i].awqos    = 4'b0;
    assign m_axi[i].awregion = 4'b0;
    assign m_axi[i].awvalid  = s_axi.awvalid && aw_hit && (aw_sel == i) && !wr_busy && !wr_err && !aw_taken;
    assign m_awready[i]      = m_axi[i].awready;

    assign m_axi[i].wdata    = s_axi.wdata;
    assign m_axi[i].wstrb    = s_axi.wstrb;
    assign m_axi[i].wvalid   = s_axi.wvalid && aw_hit && (aw_sel == i) && !wr_busy && !wr_err && !w_taken;
    assign m_wready[i]       = m_axi[i].wready;

    assign m_bvalid[i]       = m_axi[i].bvalid;
    assign m_bresp[i]        = m_axi[i].bresp;
    assign m_axi[i].bready   = wr_busy && (wr_sel == i) && s_axi.bready;
end

endmodule
