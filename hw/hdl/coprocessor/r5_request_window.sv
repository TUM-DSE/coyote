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
 * Posted request window of the R5 provider. The host writes a request as whole
 * 64 B beats in any order into the data region, then writes the doorbell. The
 * window releases the request as one packet stream, the same stream the host
 * DMA request path feeds into r5_packet_queue_provider.
 *
 * Address map (byte offsets from the window base):
 *   0x000 .. MAX_BEATS*64-1  data beat i at i*64, 64-byte aligned, all bytes strobed
 *   MAX_BEATS*64             doorbell: [12:0] request bytes, [21:16] stream ID
 *   anything else            DECERR, no state change
 *
 * A doorbell is accepted only when the written beats are exactly the beats the
 * byte count needs; otherwise it answers SLVERR and discards the written beats, so
 * the host rewrites the request. Writes are accepted one at a time, and not while
 * the previous request is still streaming: the host write stalls until the packet
 * queue has taken every beat, so the buffer is never overwritten early.
 *
 * The window relies on the host issuing one single-beat write at a time (AW and W
 * together, one 64 B beat each), with the doorbell after the data beats' responses.
 */
module r5_request_window #(
    parameter integer MAX_BEATS = 16,
    parameter integer STREAM_ID_BITS = 6
) (
    input  logic aclk,
    input  logic aresetn,

    input  logic [31:0]  s_axi_awaddr,
    input  logic         s_axi_awvalid,
    output logic         s_axi_awready,
    input  logic [511:0] s_axi_wdata,
    input  logic [63:0]  s_axi_wstrb,
    input  logic         s_axi_wvalid,
    output logic         s_axi_wready,
    output logic [1:0]   s_axi_bresp,
    output logic         s_axi_bvalid,
    input  logic         s_axi_bready,

    output logic [511:0]                m_axis_request_tdata,
    output logic [63:0]                 m_axis_request_tkeep,
    output logic [STREAM_ID_BITS-1:0]   m_axis_request_tid,
    output logic                        m_axis_request_tlast,
    output logic                        m_axis_request_tvalid,
    input  logic                        m_axis_request_tready
);
    localparam integer INDEX_BITS = $clog2(MAX_BEATS);
    localparam integer COUNT_BITS = $clog2(MAX_BEATS + 1);
    localparam logic [31:0] DOORBELL = 32'(MAX_BEATS * 64);

    localparam logic [1:0] RESP_OKAY = 2'b00;
    localparam logic [1:0] RESP_SLVERR = 2'b10;
    localparam logic [1:0] RESP_DECERR = 2'b11;

    logic [511:0] beats [MAX_BEATS];
    logic [MAX_BEATS-1:0] written;
    logic busy;
    logic [COUNT_BITS-1:0] out_count;
    logic [COUNT_BITS-1:0] out_index;
    logic [12:0] out_bytes;
    logic [STREAM_ID_BITS-1:0] out_id;

    logic accept;
    logic [1:0] resp;
    logic [12:0] doorbell_bytes;
    logic [COUNT_BITS:0] doorbell_beats;
    logic doorbell_ok;
    logic [INDEX_BITS-1:0] index;
    logic [6:0] last_rem;
    logic [63:0] last_keep;

    always_comb begin
        resp = RESP_OKAY;
        if (s_axi_awaddr < DOORBELL) begin
            if (s_axi_awaddr[5:0] != 6'd0 || s_axi_wstrb != '1) resp = RESP_SLVERR;
        end else if (s_axi_awaddr == DOORBELL) begin
            if (!doorbell_ok) resp = RESP_SLVERR;
        end else begin
            resp = RESP_DECERR;
        end
    end

    assign accept = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid && !busy;
    assign s_axi_awready = accept;
    assign s_axi_wready = accept;

    assign doorbell_bytes = s_axi_wdata[12:0];
    assign doorbell_beats = (COUNT_BITS+1)'((doorbell_bytes + 13'd63) >> 6);
    assign index = s_axi_awaddr[6 +: INDEX_BITS];
    assign doorbell_ok = doorbell_bytes != 13'd0 && doorbell_bytes <= 13'(MAX_BEATS * 64) &&
                         written == ((MAX_BEATS'(1) << doorbell_beats) - MAX_BEATS'(1));

    // Keep of the final beat: the bytes that remain after the full beats.
    assign last_rem = 7'(out_bytes - 13'(64 * (out_count - 1)));
    assign last_keep = last_rem == 7'd64 ? '1 : (64'd1 << last_rem) - 64'd1;

    assign m_axis_request_tvalid = busy;
    assign m_axis_request_tdata = beats[out_index[INDEX_BITS-1:0]];
    assign m_axis_request_tlast = out_index == out_count - 1'b1;
    assign m_axis_request_tkeep = m_axis_request_tlast ? last_keep : '1;
    assign m_axis_request_tid = out_id;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_bvalid <= 1'b0;
            s_axi_bresp <= RESP_OKAY;
            written <= '0;
            busy <= 1'b0;
            out_count <= '0;
            out_index <= '0;
            out_bytes <= '0;
            out_id <= '0;
        end else begin
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;

            if (busy && m_axis_request_tready) begin
                out_index <= out_index + 1'b1;
                if (m_axis_request_tlast) begin
                    busy <= 1'b0;
                    written <= '0;
                end
            end

            if (accept) begin
                if (resp == RESP_OKAY && s_axi_awaddr < DOORBELL) begin
                    beats[index] <= s_axi_wdata;
                    written[index] <= 1'b1;
                end else if (resp == RESP_OKAY) begin
                    busy <= 1'b1;
                    out_count <= COUNT_BITS'(doorbell_beats);
                    out_index <= '0;
                    out_bytes <= doorbell_bytes;
                    out_id <= s_axi_wdata[16 +: STREAM_ID_BITS];
                end else if (s_axi_awaddr == DOORBELL) begin
                    written <= '0;
                end
                s_axi_bresp <= resp;
                s_axi_bvalid <= 1'b1;
            end
        end
    end
endmodule
