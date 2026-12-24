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

// Limits the H2C data in flight at the QDMA read path. A request is split into
// descriptors of at most H2C_CHUNK_BYTES, each forming part of one SOP..EOP packet
// (PG347 "Internal and Bypass Modes": multi-descriptor packets are fed sequentially),
// so the shell still sees one TLAST and one completion per request.
// A descriptor is issued when its ceil(len/64) beats fit in H2C_INFLIGHT_BEATS together
// with the beats issued but not yet accepted on the QDMA H2C stream. Requests that fit
// are issued without delay. A beat accepted in the same cycle frees its slot, so the
// command valid depends combinationally on H2C data acceptance (qdma_out.tready).
// With EN_H2C_INFLIGHT_LIMIT=0 the module is a pass-through.
module qdma_rd_chunker #(
    parameter integer EN_H2C_INFLIGHT_LIMIT = 0,
    parameter integer H2C_CHUNK_BYTES = 448,
    parameter integer H2C_INFLIGHT_BEATS = 7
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

    // Data beat accepted from the QDMA H2C stream (frees its beat in the budget)
    input  logic                    data_beat
);

generate
if (EN_H2C_INFLIGHT_LIMIT != 0) begin : g_limit
    localparam integer BEAT_BYTES = AXI_DATA_BITS/8;
    // Beats per full chunk; H2C_CHUNK_BYTES is a multiple of 64 and at most the budget
    localparam integer CHUNK_BEATS = H2C_CHUNK_BYTES / BEAT_BYTES;

    logic [7:0]             beats;      // beats issued and not yet accepted on the QDMA H2C stream
    logic                   hold;       // part of the request is issued; its rest is in h_*
    logic [PADDR_BITS-1:0]  h_addr;
    logic [LEN_BITS-1:0]    h_rem;
    logic [11:0]            h_qid;

    // Next descriptor: the rest of a held request, or the arbiter's request
    wire [PADDR_BITS-1:0]   c_addr = hold ? h_addr : req_paddr;
    wire [LEN_BITS-1:0]     c_rem  = hold ? h_rem  : req_len;
    wire [11:0]             c_qid  = hold ? h_qid  : req_qid;
    wire                    c_last = c_rem <= H2C_CHUNK_BYTES;
    wire [15:0]             c_len  = c_last ? c_rem[15:0] : 16'(H2C_CHUNK_BYTES);
    // Last chunk: ceil(len/64) beats, a zero-length request still produces one marker beat
    wire [7:0]              last_beats = 8'(((c_rem + BEAT_BYTES - 1) / BEAT_BYTES) + (c_rem == 0));
    wire [7:0]              c_beats = c_last ? last_beats : 8'(CHUNK_BEATS);

    wire                    beat = data_beat && beats != 0;
    // A beat accepted this cycle frees its budget slot in the same cycle
    wire [8:0]              need = 9'(beats) - 9'(beat) + 9'(c_beats);
    wire                    fits = need <= H2C_INFLIGHT_BEATS;
    wire                    c_valid = (hold || req_valid) && fits;
    wire                    fire = c_valid && cmd_ready;

    assign cmd_valid = c_valid;
    assign req_ready = !hold && fire;
    assign cmd_addr  = c_addr;
    assign cmd_len   = c_len;
    assign cmd_qid   = c_qid;
    assign cmd_sop   = !hold;
    assign cmd_eop   = c_last;

    always_ff @(posedge aclk) begin
        if (aresetn == 1'b0) begin
            beats <= 0;
            hold  <= 1'b0;
        end else begin
            beats <= 8'(beats + (fire ? c_beats : 8'd0) - (beat ? 8'd1 : 8'd0));
            if (fire) begin
                hold <= !c_last;
            end
        end
    end

    always_ff @(posedge aclk) begin
        if (fire) begin
            h_addr <= c_addr + c_len;
            h_rem  <= c_rem - c_len;
            h_qid  <= c_qid;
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
