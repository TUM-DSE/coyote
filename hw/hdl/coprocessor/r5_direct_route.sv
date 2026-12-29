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
 * Direct R5 window onto one coprocessor accelerator port (32-bit R5 to 64-bit accelerator).
 *
 * The window is 8 KiB at BASE:
 *   +0x0000  identity (read-only)
 *   +0x0004  identity version (read-only)
 *   +0x0008  scratch (read/write)
 *   +0x1000  accelerator page, mapped 1:1 onto m_axi offsets 0x000-0xFFF
 * Everything else answers DECERR. One access is in flight at a time, so each R5
 * load or store is one accelerator access. A 32-bit access uses the 64-bit lane
 * given by address bit 2. While decouple is high, no request is issued and no
 * response is returned (as the PR branch of axil_decoupler).
 */
module r5_direct_route #(
    parameter logic [31:0] BASE     = 32'h8002_0000,
    parameter logic [31:0] IDENTITY = 32'h5250_5543,
    parameter logic [31:0] VERSION  = 32'd1
) (
    input  logic aclk,
    input  logic aresetn,
    input  logic decouple,

    AXI4L.s     s_axi,
    AXI4L.m     m_axi
);

localparam logic [1:0] OKAY   = 2'b00;
localparam logic [1:0] DECERR = 2'b11;

typedef enum logic [1:0] {IDLE, ISSUE, WAIT, RESP} state_t;
state_t state;

logic [31:0] req_addr;
logic [31:0] req_wdata;
logic [3:0]  req_wstrb;
logic        req_write;
logic        a_sent;
logic        w_sent;
logic [1:0]  resp_code;
logic [31:0] rdata_r;
logic [31:0] scratch;

logic [31:0] s_awaddr, s_araddr, s_wdata;
logic [3:0]  s_wstrb;
logic [63:0] m_rdata;
assign s_awaddr = s_axi.awaddr;
assign s_araddr = s_axi.araddr;
assign s_wdata  = s_axi.wdata;
assign s_wstrb  = s_axi.wstrb;
assign m_rdata  = m_axi.rdata;

logic        wr_go;
logic        rd_go;
logic [31:0] go_addr;
logic        go_in;
logic        go_acc;
logic [11:0] go_off;

assign wr_go = state == IDLE && !decouple && s_axi.awvalid && s_axi.wvalid;
assign rd_go = state == IDLE && !decouple && !(s_axi.awvalid && s_axi.wvalid) && s_axi.arvalid;
assign go_addr = wr_go ? s_awaddr : s_araddr;
assign go_in   = go_addr[31:13] == BASE[31:13];
assign go_acc  = go_in && go_addr[12];
assign go_off  = go_addr[11:0];

assign s_axi.awready = wr_go;
assign s_axi.wready  = wr_go;
assign s_axi.arready = rd_go;

logic a_done;
logic w_done;
assign a_done = a_sent || (req_write ? (m_axi.awvalid && m_axi.awready) : (m_axi.arvalid && m_axi.arready));
assign w_done = !req_write || w_sent || (m_axi.wvalid && m_axi.wready);

function automatic logic [31:0] merge32(input logic [31:0] old, input logic [31:0] neu,
                                        input logic [3:0] strb);
    logic [31:0] result;
    for (int k = 0; k < 4; k++) result[8*k +: 8] = strb[k] ? neu[8*k +: 8] : old[8*k +: 8];
    return result;
endfunction

assign m_axi.awaddr  = {req_addr[11:3], 3'b0};
assign m_axi.awprot  = 3'b000;
assign m_axi.awqos   = '0;
assign m_axi.awregion = '0;
assign m_axi.awvalid = state == ISSUE && req_write && !a_sent && !decouple;
assign m_axi.wdata   = req_addr[2] ? {req_wdata, 32'b0} : {32'b0, req_wdata};
assign m_axi.wstrb   = req_addr[2] ? {req_wstrb, 4'b0} : {4'b0, req_wstrb};
assign m_axi.wvalid  = state == ISSUE && req_write && !w_sent && !decouple;
assign m_axi.bready  = state == WAIT && req_write && !decouple;
assign m_axi.araddr  = {req_addr[11:3], 3'b0};
assign m_axi.arprot  = 3'b000;
assign m_axi.arqos   = '0;
assign m_axi.arregion = '0;
assign m_axi.arvalid = state == ISSUE && !req_write && !a_sent && !decouple;
assign m_axi.rready  = state == WAIT && !req_write && !decouple;
assign s_axi.bresp   = resp_code;
assign s_axi.bvalid  = state == RESP && req_write && !decouple;
assign s_axi.rdata   = rdata_r;
assign s_axi.rresp   = resp_code;
assign s_axi.rvalid  = state == RESP && !req_write && !decouple;

always_ff @(posedge aclk) begin
    if (!aresetn) begin
        state     <= IDLE;
        a_sent    <= 1'b0;
        w_sent    <= 1'b0;
        req_write <= 1'b0;
        resp_code <= OKAY;
        rdata_r   <= '0;
        scratch   <= '0;
    end else begin
        case (state)
            IDLE: begin
                if (wr_go || rd_go) begin
                    req_addr  <= go_addr;
                    req_wdata <= s_wdata;
                    req_wstrb <= s_wstrb;
                    req_write <= wr_go;
                    a_sent    <= 1'b0;
                    w_sent    <= 1'b0;
                    rdata_r   <= '0;
                    resp_code <= DECERR;
                    if (go_acc) begin
                        state <= ISSUE;
                    end else begin
                        state <= RESP;
                        if (wr_go) begin
                            if (go_in && go_off == 12'h008) begin
                                scratch   <= merge32(scratch, s_wdata, s_wstrb);
                                resp_code <= OKAY;
                            end
                        end else if (go_in) begin
                            case (go_off)
                                12'h000: begin rdata_r <= IDENTITY; resp_code <= OKAY; end
                                12'h004: begin rdata_r <= VERSION;  resp_code <= OKAY; end
                                12'h008: begin rdata_r <= scratch;  resp_code <= OKAY; end
                                default: ;
                            endcase
                        end
                    end
                end
            end
            ISSUE: begin
                if (!decouple) begin
                    a_sent <= a_done;
                    w_sent <= w_done;
                    if (a_done && w_done) state <= WAIT;
                end
            end
            WAIT: begin
                if (!decouple) begin
                    if (req_write && m_axi.bvalid) begin
                        resp_code <= m_axi.bresp;
                        state     <= RESP;
                    end else if (!req_write && m_axi.rvalid) begin
                        resp_code <= m_axi.rresp;
                        rdata_r   <= req_addr[2] ? m_rdata[63:32] : m_rdata[31:0];
                        state     <= RESP;
                    end
                end
            end
            RESP: begin
                if (!decouple && (req_write ? s_axi.bready : s_axi.rready))
                    state <= IDLE;
            end
            default: state <= IDLE;
        endcase
    end
end

endmodule
