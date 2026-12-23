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
 * Two AXI4-Lite masters onto one slave, without added latency.
 *
 * Reads and writes are arbitrated independently. A direction belongs to one
 * master while that master has transactions outstanding (or a request waiting
 * for ready), so responses need no IDs; it changes hands round-robin when the
 * direction is idle. Requests and responses pass combinationally.
 */
module axil_mux2 (
    input  logic    aclk,
    input  logic    aresetn,

    AXI4L.s         s_axi_0,
    AXI4L.s         s_axi_1,
    AXI4L.m         m_axi
);

// ---------------------------------------------------------------------------
// Reads
// ---------------------------------------------------------------------------
logic [3:0] rd_out;           // reads accepted and not yet answered
logic       rd_owner;         // master owning the read direction
logic       rd_hold;          // a request was presented and not taken
logic       rd_last;          // master granted last (round-robin)
logic       rd_sel;

always_comb begin
    if (rd_out != 0 || rd_hold) begin
        rd_sel = rd_owner;
    end else if (s_axi_0.arvalid && s_axi_1.arvalid) begin
        rd_sel = !rd_last;
    end else begin
        rd_sel = s_axi_1.arvalid;
    end
end

assign m_axi.arvalid  = rd_sel ? s_axi_1.arvalid  : s_axi_0.arvalid;
assign m_axi.araddr   = rd_sel ? s_axi_1.araddr   : s_axi_0.araddr;
assign m_axi.arprot   = rd_sel ? s_axi_1.arprot   : s_axi_0.arprot;
assign m_axi.arqos    = rd_sel ? s_axi_1.arqos    : s_axi_0.arqos;
assign m_axi.arregion = rd_sel ? s_axi_1.arregion : s_axi_0.arregion;
assign s_axi_0.arready = !rd_sel && m_axi.arready;
assign s_axi_1.arready =  rd_sel && m_axi.arready;

assign s_axi_0.rvalid = !rd_owner && m_axi.rvalid;
assign s_axi_1.rvalid =  rd_owner && m_axi.rvalid;
assign s_axi_0.rdata  = m_axi.rdata;
assign s_axi_1.rdata  = m_axi.rdata;
assign s_axi_0.rresp  = m_axi.rresp;
assign s_axi_1.rresp  = m_axi.rresp;
assign m_axi.rready   = rd_owner ? s_axi_1.rready : s_axi_0.rready;

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        rd_out   <= '0;
        rd_owner <= 1'b0;
        rd_hold  <= 1'b0;
        rd_last  <= 1'b0;
    end else begin
        rd_owner <= rd_sel;
        rd_hold  <= m_axi.arvalid && !m_axi.arready;
        if (m_axi.arvalid && m_axi.arready) rd_last <= rd_sel;
        case ({m_axi.arvalid && m_axi.arready, m_axi.rvalid && m_axi.rready})
            2'b10:   rd_out <= rd_out + 1;
            2'b01:   rd_out <= rd_out - 1;
            default: ;
        endcase
    end
end

// ---------------------------------------------------------------------------
// Writes (AW and W of a master stay with that master until its B returns)
// ---------------------------------------------------------------------------
logic [3:0] aw_out, w_out;    // AW / W accepted and not yet answered
logic       wr_owner;
logic       wr_hold;
logic       wr_last;
logic       wr_sel;
logic       req_0, req_1;

assign req_0 = s_axi_0.awvalid || s_axi_0.wvalid;
assign req_1 = s_axi_1.awvalid || s_axi_1.wvalid;

always_comb begin
    if (aw_out != 0 || w_out != 0 || wr_hold) begin
        wr_sel = wr_owner;
    end else if (req_0 && req_1) begin
        wr_sel = !wr_last;
    end else begin
        wr_sel = req_1;
    end
end

assign m_axi.awvalid  = wr_sel ? s_axi_1.awvalid  : s_axi_0.awvalid;
assign m_axi.awaddr   = wr_sel ? s_axi_1.awaddr   : s_axi_0.awaddr;
assign m_axi.awprot   = wr_sel ? s_axi_1.awprot   : s_axi_0.awprot;
assign m_axi.awqos    = wr_sel ? s_axi_1.awqos    : s_axi_0.awqos;
assign m_axi.awregion = wr_sel ? s_axi_1.awregion : s_axi_0.awregion;
assign m_axi.wvalid   = wr_sel ? s_axi_1.wvalid   : s_axi_0.wvalid;
assign m_axi.wdata    = wr_sel ? s_axi_1.wdata    : s_axi_0.wdata;
assign m_axi.wstrb    = wr_sel ? s_axi_1.wstrb    : s_axi_0.wstrb;
assign s_axi_0.awready = !wr_sel && m_axi.awready;
assign s_axi_1.awready =  wr_sel && m_axi.awready;
assign s_axi_0.wready  = !wr_sel && m_axi.wready;
assign s_axi_1.wready  =  wr_sel && m_axi.wready;

assign s_axi_0.bvalid = !wr_owner && m_axi.bvalid;
assign s_axi_1.bvalid =  wr_owner && m_axi.bvalid;
assign s_axi_0.bresp  = m_axi.bresp;
assign s_axi_1.bresp  = m_axi.bresp;
assign m_axi.bready   = wr_owner ? s_axi_1.bready : s_axi_0.bready;

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        aw_out   <= '0;
        w_out    <= '0;
        wr_owner <= 1'b0;
        wr_hold  <= 1'b0;
        wr_last  <= 1'b0;
    end else begin
        wr_owner <= wr_sel;
        wr_hold  <= (m_axi.awvalid && !m_axi.awready) || (m_axi.wvalid && !m_axi.wready);
        if ((m_axi.awvalid && m_axi.awready) || (m_axi.wvalid && m_axi.wready)) wr_last <= wr_sel;
        case ({m_axi.awvalid && m_axi.awready, m_axi.bvalid && m_axi.bready})
            2'b10:   aw_out <= aw_out + 1;
            2'b01:   aw_out <= aw_out - 1;
            default: ;
        endcase
        case ({m_axi.wvalid && m_axi.wready, m_axi.bvalid && m_axi.bready})
            2'b10:   w_out <= w_out + 1;
            2'b01:   w_out <= w_out - 1;
            default: ;
        endcase
    end
end

endmodule
