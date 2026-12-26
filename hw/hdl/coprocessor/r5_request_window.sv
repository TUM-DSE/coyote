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
 * Posted request window of the R5 provider. The host writes a request as 64 B
 * beats in any order into the data region, then writes the doorbell. The window
 * releases the request as one packet stream, the same stream the host DMA request
 * path feeds into r5_packet_queue_provider.
 *
 * Address map (byte offsets from the window base):
 *   0x000 .. MAX_BEATS*64-1  data beat i at i*64, 64-byte aligned
 *   MAX_BEATS*64             doorbell: [12:0] request bytes, [21:16] stream ID
 *   anything else            DECERR, no state change
 *
 * HOST_DATA_BITS is the width of the host port: 512, or 64 for a 64-bit AXI4-Lite
 * path. A write may carry any strobes made of whole 4-byte groups, so a beat can
 * arrive in pieces in any order (the PCIe path splits a 64 B write-combining line
 * into 16 B beats, a string copy into 4 B ones). Each beat has a 4-byte written
 * mask, and a beat is complete when its mask is full. A rewrite overwrites. A
 * doorbell is accepted only when the complete beats are exactly the beats the byte
 * count needs and no other beat is touched; otherwise it answers SLVERR, discards
 * the written data, and records the error. A write with a partial 4-byte group or
 * no strobe answers SLVERR and changes nothing.
 *
 * A write is accepted only while no request is streaming: the host write stalls
 * until the packet queue has taken every beat, so the buffer is never overwritten
 * early. Errors are sticky until a clear: the count of refused writes and
 * doorbells, the last error response, and the last refused doorbell word.
 *
 * A doorbell that starts a packet is presented on start_req and accepted only while
 * start_ok is high. The packet queue lowers start_ok while a DMA packet is open, so
 * the window never interleaves with it: the doorbell waits until that packet ends.
 */
module r5_request_window #(
    parameter integer MAX_BEATS = 16,
    parameter integer HOST_DATA_BITS = 512,
    parameter integer STREAM_ID_BITS = 6
) (
    input  logic aclk,
    input  logic aresetn,

    input  logic [31:0]                 s_axi_awaddr,
    input  logic                        s_axi_awvalid,
    output logic                        s_axi_awready,
    input  logic [HOST_DATA_BITS-1:0]   s_axi_wdata,
    input  logic [HOST_DATA_BITS/8-1:0] s_axi_wstrb,
    input  logic                        s_axi_wvalid,
    output logic                        s_axi_wready,
    output logic [1:0]                  s_axi_bresp,
    output logic                        s_axi_bvalid,
    input  logic                        s_axi_bready,

    output logic [511:0]                m_axis_request_tdata,
    output logic [63:0]                 m_axis_request_tkeep,
    output logic [STREAM_ID_BITS-1:0]   m_axis_request_tid,
    output logic                        m_axis_request_tlast,
    output logic                        m_axis_request_tvalid,
    input  logic                        m_axis_request_tready,

    // Doorbell that starts a packet is presented (start_req) and accepted only with start_ok.
    output logic                        start_req,
    input  logic                        start_ok = 1'b1,

    // Sticky error state, read by the host through the provider registers.
    input  logic        error_clear,
    output logic        error_sticky,
    output logic [1:0]  error_last_resp,
    output logic [15:0] error_count,
    output logic [31:0] error_last_doorbell
);
    localparam integer WORD_BITS = HOST_DATA_BITS;
    localparam integer WORD_BYTES = WORD_BITS / 8;
    localparam integer WORD_GROUPS = WORD_BYTES / 4;
    localparam integer WORDS = 512 / WORD_BITS;
    localparam integer WORD_INDEX_BITS = $clog2(WORDS);
    localparam integer WORD_SEL_BITS = WORD_INDEX_BITS > 0 ? WORD_INDEX_BITS : 1;
    localparam integer INDEX_BITS = $clog2(MAX_BEATS);
    localparam integer COUNT_BITS = $clog2(MAX_BEATS + 1);
    localparam integer BEAT_GROUPS = 16;
    localparam logic [31:0] DOORBELL = 32'(MAX_BEATS * 64);
    localparam logic [1:0] RESP_OKAY = 2'b00;
    localparam logic [1:0] RESP_SLVERR = 2'b10;
    localparam logic [1:0] RESP_DECERR = 2'b11;

    logic [511:0] beats [MAX_BEATS];
    // Written mask, one bit per 4-byte group of each beat.
    logic [BEAT_GROUPS-1:0] written [MAX_BEATS];
    logic busy;
    logic [COUNT_BITS-1:0] out_count;
    logic [COUNT_BITS-1:0] out_index;
    logic [12:0] out_bytes;
    logic [STREAM_ID_BITS-1:0] out_id;

    logic accept;
    logic [1:0] resp;
    logic [INDEX_BITS-1:0] index;
    logic [WORD_SEL_BITS-1:0] word;
    logic strobes_ok;
    logic [WORD_GROUPS-1:0] groups;
    logic [12:0] doorbell_bytes;
    logic [COUNT_BITS:0] doorbell_beats;
    logic doorbell_ok;
    logic [6:0] last_rem;
    logic [63:0] last_keep;

    assign index = s_axi_awaddr[6 +: INDEX_BITS];
    assign word = WORD_SEL_BITS'(s_axi_awaddr[5:0] / WORD_BYTES);
    // Strobes in whole 4-byte groups, at least one.
    always_comb begin
        strobes_ok = s_axi_wstrb != '0;
        for (int g = 0; g < WORD_GROUPS; g++) begin
            groups[g] = s_axi_wstrb[4*g];
            if (s_axi_wstrb[4*g +: 4] != 4'h0 && s_axi_wstrb[4*g +: 4] != 4'hf) strobes_ok = 1'b0;
        end
    end

    assign doorbell_bytes = s_axi_wdata[12:0];
    assign doorbell_beats = (COUNT_BITS + 1)'((doorbell_bytes + 13'd63) >> 6);
    // The beats the byte count needs are complete; no other beat has been written.
    always_comb begin
        doorbell_ok = doorbell_bytes != 13'd0 && doorbell_bytes <= 13'(MAX_BEATS * 64);
        for (int i = 0; i < MAX_BEATS; i++) begin
            if (i < doorbell_beats) begin
                if (written[i] != '1) doorbell_ok = 1'b0;
            end else if (written[i] != '0) begin
                doorbell_ok = 1'b0;
            end
        end
    end

    always_comb begin
        resp = RESP_OKAY;
        if (s_axi_awaddr < DOORBELL) begin
            if (!strobes_ok) resp = RESP_SLVERR;
        end else if (s_axi_awaddr == DOORBELL) begin
            if (!doorbell_ok) resp = RESP_SLVERR;
        end else begin
            resp = RESP_DECERR;
        end
    end

    assign start_req = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid && !busy &&
                       s_axi_awaddr == DOORBELL && doorbell_ok;
    assign accept = s_axi_awvalid && s_axi_wvalid && !s_axi_bvalid && !busy &&
                    (!start_req || start_ok);
    assign s_axi_awready = accept;
    assign s_axi_wready = accept;

    // Keep of the final beat: the bytes that remain after the full beats.
    assign last_rem = 7'(out_bytes - 13'(64 * (out_count - 1)));
    assign last_keep = last_rem == 7'd64 ? '1 : (64'd1 << last_rem) - 64'd1;

    assign m_axis_request_tvalid = busy;
    assign m_axis_request_tdata = beats[out_index[INDEX_BITS-1:0]];
    assign m_axis_request_tlast = out_index == out_count - 1'b1;
    assign m_axis_request_tkeep = m_axis_request_tlast ? last_keep : '1;
    assign m_axis_request_tid = out_id;

    always_ff @(posedge aclk) begin
        if (accept && resp == RESP_OKAY && s_axi_awaddr < DOORBELL) begin
            for (int b = 0; b < WORD_BYTES; b++) begin
                if (s_axi_wstrb[b]) beats[index][(word*WORD_BYTES + b)*8 +: 8] <= s_axi_wdata[b*8 +: 8];
            end
        end
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_bvalid <= 1'b0;
            s_axi_bresp <= RESP_OKAY;
            for (int i = 0; i < MAX_BEATS; i++) written[i] <= '0;
            busy <= 1'b0;
            out_count <= '0;
            out_index <= '0;
            out_bytes <= '0;
            out_id <= '0;
            error_sticky <= 1'b0;
            error_last_resp <= RESP_OKAY;
            error_count <= '0;
            error_last_doorbell <= '0;
        end else begin
            if (s_axi_bvalid && s_axi_bready) s_axi_bvalid <= 1'b0;

            if (busy && m_axis_request_tready) begin
                out_index <= out_index + 1'b1;
                if (m_axis_request_tlast) begin
                    busy <= 1'b0;
                    for (int i = 0; i < MAX_BEATS; i++) written[i] <= '0;
                end
            end

            if (error_clear) begin
                error_sticky <= 1'b0;
                error_count <= '0;
            end

            if (accept) begin
                if (resp == RESP_OKAY && s_axi_awaddr < DOORBELL) begin
                    for (int g = 0; g < WORD_GROUPS; g++) begin
                        if (groups[g]) written[index][(word*WORD_BYTES)/4 + g] <= 1'b1;
                    end
                end else if (resp == RESP_OKAY) begin
                    busy <= 1'b1;
                    out_count <= COUNT_BITS'(doorbell_beats);
                    out_index <= '0;
                    out_bytes <= doorbell_bytes;
                    out_id <= s_axi_wdata[16 +: STREAM_ID_BITS];
                end else begin
                    if (s_axi_awaddr == DOORBELL) begin
                        for (int i = 0; i < MAX_BEATS; i++) written[i] <= '0;
                        error_last_doorbell <= s_axi_wdata[31:0];
                    end
                    error_sticky <= 1'b1;
                    error_last_resp <= resp;
                    if (error_count != '1) error_count <= error_count + 1'b1;
                end
                s_axi_bresp <= resp;
                s_axi_bvalid <= 1'b1;
            end
        end
    end
endmodule
