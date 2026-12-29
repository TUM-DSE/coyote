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
 * Low-latency AXI4-Lite clock crossing for single-outstanding control traffic.
 *
 * Each channel group crosses with one xpm_cdc_handshake (two synchronizer
 * stages each way, constraints supplied by the XPM): AR, R, AW+W together, and
 * B. A transfer is presented on the far side as soon as its request has been
 * synchronized, so a read costs about three cycles of each clock per
 * direction, instead of the asynchronous FIFOs of a clock-converter IP.
 *
 * The crossing carries one read and one write at a time: a channel accepts the
 * next transfer once the previous handshake has returned to zero. AW and W are
 * accepted together. Protection bits are not carried (driven 0).
 */
module axil_handshake_ccross #(
    parameter integer ADDR_BITS = AXI_ADDR_BITS,
    parameter integer DATA_BITS = AXIL_DATA_BITS,
    parameter integer SYNC_FF   = 2
) (
    input  logic    s_aclk,
    input  logic    s_aresetn,
    input  logic    m_aclk,
    input  logic    m_aresetn,

    AXI4L.s         s_axi,
    AXI4L.m         m_axi
);

localparam integer STRB_BITS = DATA_BITS / 8;

// ---------------------------------------------------------------------------
// AR: s_aclk -> m_aclk
// ---------------------------------------------------------------------------
logic                   ar_send, ar_rcv, ar_req, ar_ack;
logic [ADDR_BITS-1:0]   ar_src, ar_dst;

assign s_axi.arready = !ar_send && !ar_rcv;

always_ff @(posedge s_aclk) begin
    if (!s_aresetn) begin
        ar_send <= 1'b0;
    end else if (s_axi.arvalid && s_axi.arready) begin
        ar_send <= 1'b1;
    end else if (ar_rcv) begin
        ar_send <= 1'b0;
    end
end

always_ff @(posedge s_aclk) begin
    if (s_axi.arvalid && s_axi.arready) ar_src <= s_axi.araddr[ADDR_BITS-1:0];
end

xpm_cdc_handshake #(
    .DEST_EXT_HSK(1), .DEST_SYNC_FF(SYNC_FF), .INIT_SYNC_FF(0),
    .SIM_ASSERT_CHK(0), .SRC_SYNC_FF(SYNC_FF), .WIDTH(ADDR_BITS)
) inst_ar (
    .src_clk(s_aclk), .src_in(ar_src), .src_send(ar_send), .src_rcv(ar_rcv),
    .dest_clk(m_aclk), .dest_req(ar_req), .dest_ack(ar_ack), .dest_out(ar_dst)
);

assign m_axi.arvalid  = ar_req && !ar_ack;
assign m_axi.araddr   = ar_dst;
assign m_axi.arprot   = 3'b000;
assign m_axi.arqos    = 4'b0;
assign m_axi.arregion = 4'b0;

always_ff @(posedge m_aclk) begin
    if (!m_aresetn) begin
        ar_ack <= 1'b0;
    end else if (m_axi.arvalid && m_axi.arready) begin
        ar_ack <= 1'b1;
    end else if (!ar_req) begin
        ar_ack <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// R: m_aclk -> s_aclk
// ---------------------------------------------------------------------------
logic                   r_send, r_rcv, r_req, r_ack;
logic [DATA_BITS+1:0]   r_src, r_dst;

assign m_axi.rready = !r_send && !r_rcv;

always_ff @(posedge m_aclk) begin
    if (!m_aresetn) begin
        r_send <= 1'b0;
    end else if (m_axi.rvalid && m_axi.rready) begin
        r_send <= 1'b1;
    end else if (r_rcv) begin
        r_send <= 1'b0;
    end
end

always_ff @(posedge m_aclk) begin
    if (m_axi.rvalid && m_axi.rready) r_src <= {m_axi.rresp, m_axi.rdata};
end

xpm_cdc_handshake #(
    .DEST_EXT_HSK(1), .DEST_SYNC_FF(SYNC_FF), .INIT_SYNC_FF(0),
    .SIM_ASSERT_CHK(0), .SRC_SYNC_FF(SYNC_FF), .WIDTH(DATA_BITS+2)
) inst_r (
    .src_clk(m_aclk), .src_in(r_src), .src_send(r_send), .src_rcv(r_rcv),
    .dest_clk(s_aclk), .dest_req(r_req), .dest_ack(r_ack), .dest_out(r_dst)
);

assign s_axi.rvalid = r_req && !r_ack;
assign {s_axi.rresp, s_axi.rdata} = r_dst;

always_ff @(posedge s_aclk) begin
    if (!s_aresetn) begin
        r_ack <= 1'b0;
    end else if (s_axi.rvalid && s_axi.rready) begin
        r_ack <= 1'b1;
    end else if (!r_req) begin
        r_ack <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// AW+W: s_aclk -> m_aclk
// ---------------------------------------------------------------------------
logic                                   w_send, w_rcv, w_req, w_ack;
logic [ADDR_BITS+DATA_BITS+STRB_BITS-1:0] w_src, w_dst;
logic                                   aw_done, w_done;
logic                                   w_accept;

assign w_accept      = s_axi.awvalid && s_axi.wvalid && !w_send && !w_rcv;
assign s_axi.awready = w_accept;
assign s_axi.wready  = w_accept;

always_ff @(posedge s_aclk) begin
    if (!s_aresetn) begin
        w_send <= 1'b0;
    end else if (w_accept) begin
        w_send <= 1'b1;
    end else if (w_rcv) begin
        w_send <= 1'b0;
    end
end

always_ff @(posedge s_aclk) begin
    if (w_accept) w_src <= {s_axi.awaddr[ADDR_BITS-1:0], s_axi.wdata, s_axi.wstrb};
end

xpm_cdc_handshake #(
    .DEST_EXT_HSK(1), .DEST_SYNC_FF(SYNC_FF), .INIT_SYNC_FF(0),
    .SIM_ASSERT_CHK(0), .SRC_SYNC_FF(SYNC_FF), .WIDTH(ADDR_BITS+DATA_BITS+STRB_BITS)
) inst_w (
    .src_clk(s_aclk), .src_in(w_src), .src_send(w_send), .src_rcv(w_rcv),
    .dest_clk(m_aclk), .dest_req(w_req), .dest_ack(w_ack), .dest_out(w_dst)
);

assign m_axi.awvalid  = w_req && !w_ack && !aw_done;
assign m_axi.wvalid   = w_req && !w_ack && !w_done;
assign {m_axi.awaddr, m_axi.wdata, m_axi.wstrb} = w_dst;
assign m_axi.awprot   = 3'b000;
assign m_axi.awqos    = 4'b0;
assign m_axi.awregion = 4'b0;

always_ff @(posedge m_aclk) begin
    if (!m_aresetn) begin
        w_ack   <= 1'b0;
        aw_done <= 1'b0;
        w_done  <= 1'b0;
    end else if (w_req && !w_ack) begin
        if (m_axi.awvalid && m_axi.awready) aw_done <= 1'b1;
        if (m_axi.wvalid && m_axi.wready)   w_done  <= 1'b1;
        if ((aw_done || m_axi.awready) && (w_done || m_axi.wready)) w_ack <= 1'b1;
    end else if (!w_req) begin
        w_ack   <= 1'b0;
        aw_done <= 1'b0;
        w_done  <= 1'b0;
    end
end

// ---------------------------------------------------------------------------
// B: m_aclk -> s_aclk
// ---------------------------------------------------------------------------
logic           b_send, b_rcv, b_req, b_ack;
logic [1:0]     b_src, b_dst;

assign m_axi.bready = !b_send && !b_rcv;

always_ff @(posedge m_aclk) begin
    if (!m_aresetn) begin
        b_send <= 1'b0;
    end else if (m_axi.bvalid && m_axi.bready) begin
        b_send <= 1'b1;
    end else if (b_rcv) begin
        b_send <= 1'b0;
    end
end

always_ff @(posedge m_aclk) begin
    if (m_axi.bvalid && m_axi.bready) b_src <= m_axi.bresp;
end

xpm_cdc_handshake #(
    .DEST_EXT_HSK(1), .DEST_SYNC_FF(SYNC_FF), .INIT_SYNC_FF(0),
    .SIM_ASSERT_CHK(0), .SRC_SYNC_FF(SYNC_FF), .WIDTH(2)
) inst_b (
    .src_clk(m_aclk), .src_in(b_src), .src_send(b_send), .src_rcv(b_rcv),
    .dest_clk(s_aclk), .dest_req(b_req), .dest_ack(b_ack), .dest_out(b_dst)
);

assign s_axi.bvalid = b_req && !b_ack;
assign s_axi.bresp  = b_dst;

always_ff @(posedge s_aclk) begin
    if (!s_aresetn) begin
        b_ack <= 1'b0;
    end else if (s_axi.bvalid && s_axi.bready) begin
        b_ack <= 1'b1;
    end else if (!b_req) begin
        b_ack <= 1'b0;
    end
end

endmodule
