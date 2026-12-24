/*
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

 * The above copyright notice and this permission notice shall be included in all
 * copies or substantial portions of the Software.

 * THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
 * IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
 * FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
 * AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
 * LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
 * OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
 * SOFTWARE.
 */

import lynxTypes::*;

// Splits each H2C read request into QDMA bypass descriptors of at most
// H2C_CHUNK_BYTES. With EN_H2C_INFLIGHT_LIMIT=1 the next chunk is issued only
// after every data beat of the previous chunk has left the QDMA H2C stream, so
// at most one chunk is in flight. Chunks form one SOP..EOP packet (PG347
// "Internal and Bypass Modes": multi-descriptor packets are fed sequentially),
// so the shell still sees one TLAST and one completion per request.
// With EN_H2C_INFLIGHT_LIMIT=0 the module is a pass-through: one descriptor per request.
module qdma_rd_chunker #(
    parameter integer EN_H2C_INFLIGHT_LIMIT = 0,
    parameter integer H2C_CHUNK_BYTES = 448
) (
    input  logic                    aclk,
    input  logic                    aresetn,

    // Request from the round-robin arbiter
    input  logic                    req_valid,
    output logic                    req_ready,
    input  logic [PADDR_BITS-1:0]   req_paddr,
    input  logic [LEN_BITS-1:0]     req_len,
    input  logic [11:0]             req_qid,

    // QDMA H2C bypass command
    output logic                    cmd_valid,
    input  logic                    cmd_ready,
    output logic [PADDR_BITS-1:0]   cmd_addr,
    output logic [15:0]             cmd_len,
    output logic [11:0]             cmd_qid,
    output logic                    cmd_sop,
    output logic                    cmd_eop,

    // Data beat accepted from the QDMA H2C stream (drains the chunk in flight)
    input  logic                    data_beat
);

generate
if (EN_H2C_INFLIGHT_LIMIT != 0) begin : g_limit
    localparam integer BEAT_BYTES = AXI_DATA_BITS/8;

    logic                   hold;       // request accepted, chunks not all issued
    logic [PADDR_BITS-1:0]  addr;       // next chunk address
    logic [LEN_BITS-1:0]    rem;        // bytes of the request not yet issued
    logic [11:0]            qid;
    logic                   first;      // next chunk is the first of the request
    logic [9:0]             beats;      // data beats of the issued chunk still to drain

    wire                    last = rem <= H2C_CHUNK_BYTES;
    wire [15:0]             len = last ? rem[15:0] : 16'(H2C_CHUNK_BYTES);
    // A zero-length request still produces one marker beat
    wire [9:0]              len_beats = 10'(((len + BEAT_BYTES - 1) / BEAT_BYTES) + (len == 0));
    wire                    idle = beats == 0;
    wire                    beat = data_beat && !idle;

    assign req_ready = !hold && idle;
    assign cmd_valid = hold && idle;
    assign cmd_addr  = addr;
    assign cmd_len   = len;
    assign cmd_qid   = qid;
    assign cmd_sop   = first;
    assign cmd_eop   = last;

    always_ff @(posedge aclk) begin
        if (aresetn == 1'b0) begin
            hold  <= 1'b0;
            beats <= 0;
        end else begin
            if (req_valid && req_ready) begin
                hold  <= 1'b1;
            end else if (cmd_valid && cmd_ready && last) begin
                hold  <= 1'b0;
            end

            if (cmd_valid && cmd_ready) begin
                beats <= len_beats;
            end else if (beat) begin
                beats <= beats - 1;
            end
        end
    end

    always_ff @(posedge aclk) begin
        if (req_valid && req_ready) begin
            addr  <= req_paddr;
            rem   <= req_len;
            qid   <= req_qid;
            first <= 1'b1;
        end else if (cmd_valid && cmd_ready) begin
            addr  <= addr + len;
            rem   <= rem - len;
            first <= 1'b0;
        end
    end
end else begin : g_pass
    assign req_ready = cmd_ready;
    assign cmd_valid = req_valid;
    assign cmd_addr  = req_paddr;
    assign cmd_len   = req_len[15:0];
    assign cmd_qid   = req_qid;
    assign cmd_sop   = 1'b1;
    assign cmd_eop   = 1'b1;
end
endgenerate

endmodule
