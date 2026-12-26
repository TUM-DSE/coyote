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

// AXI4 burst front end of the request window. The host writes requests as INCR
// bursts of 64 B beats (AXI4 write bursts of up to 16 beats), with random gaps on
// the W channel and a random-stall request sink. Checks: request bytes and keep,
// stream ID and last beat; burst responses and IDs; error counting for DECERR and
// SLVERR beats; a refused doorbell discards the request until it is rewritten.
module r5_request_window_axi_tb;
    localparam integer D9_BYTES = 808;
    localparam integer D3_BYTES = 112;
    localparam logic [31:0] DOORBELL = 32'h0000_0400;
    localparam logic [1:0] RESP_OKAY = 2'b00;
    localparam logic [1:0] RESP_SLVERR = 2'b10;
    localparam logic [1:0] RESP_DECERR = 2'b11;

    logic clk = 1'b0;
    always #2 clk = ~clk;

    logic resetn;

    logic [5:0]  s_axi_awid;
    logic [31:0] s_axi_awaddr;
    logic [7:0]  s_axi_awlen;
    logic [2:0]  s_axi_awsize;
    logic        s_axi_awvalid;
    logic        s_axi_awready;
    logic [511:0] s_axi_wdata;
    logic [63:0] s_axi_wstrb;
    logic        s_axi_wvalid;
    logic        s_axi_wready;
    logic [5:0]  s_axi_bid;
    logic [1:0]  s_axi_bresp;
    logic        s_axi_bvalid;
    logic        s_axi_bready;
    logic [5:0]  s_axi_rid;
    logic [511:0] s_axi_rdata;
    logic [1:0]  s_axi_rresp;
    logic        s_axi_rlast;
    logic        s_axi_rvalid;
    logic        s_axi_rready;

    logic [31:0] win_awaddr;
    logic        win_awvalid;
    logic        win_awready;
    logic [511:0] win_wdata;
    logic [63:0] win_wstrb;
    logic        win_wvalid;
    logic        win_wready;
    logic [1:0]  win_bresp;
    logic        win_bvalid;
    logic        win_bready;

    logic [511:0] req_tdata;
    logic [63:0]  req_tkeep;
    logic [5:0]   req_tid;
    logic         req_tlast;
    logic         req_tvalid;
    logic         req_tready;

    logic        error_clear;
    logic        error_sticky;
    logic [1:0]  error_last_resp;
    logic [15:0] error_count;
    logic [31:0] error_last_doorbell;

    r5_request_window_axi #(
        .ID_BITS(6)
    ) inst_axi (
        .aclk(clk), .aresetn(resetn),
        .s_axi_awid(s_axi_awid), .s_axi_awaddr(s_axi_awaddr), .s_axi_awlen(s_axi_awlen),
        .s_axi_awsize(s_axi_awsize), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
        .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb),
        .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
        .s_axi_bid(s_axi_bid), .s_axi_bresp(s_axi_bresp),
        .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
        .s_axi_arid('0), .s_axi_arlen('0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rid(s_axi_rid), .s_axi_rdata(s_axi_rdata), .s_axi_rresp(s_axi_rresp),
        .s_axi_rlast(s_axi_rlast), .s_axi_rvalid(s_axi_rvalid), .s_axi_rready(s_axi_rready),
        .win_awaddr(win_awaddr), .win_awvalid(win_awvalid), .win_awready(win_awready),
        .win_wdata(win_wdata), .win_wstrb(win_wstrb),
        .win_wvalid(win_wvalid), .win_wready(win_wready),
        .win_bresp(win_bresp), .win_bvalid(win_bvalid), .win_bready(win_bready)
    );

    r5_request_window #(
        .MAX_BEATS(16),
        .HOST_DATA_BITS(512),
        .STREAM_ID_BITS(6)
    ) inst_window (
        .aclk(clk), .aresetn(resetn),
        .s_axi_awaddr(win_awaddr), .s_axi_awvalid(win_awvalid), .s_axi_awready(win_awready),
        .s_axi_wdata(win_wdata), .s_axi_wstrb(win_wstrb),
        .s_axi_wvalid(win_wvalid), .s_axi_wready(win_wready),
        .s_axi_bresp(win_bresp), .s_axi_bvalid(win_bvalid), .s_axi_bready(win_bready),
        .m_axis_request_tdata(req_tdata), .m_axis_request_tkeep(req_tkeep),
        .m_axis_request_tid(req_tid), .m_axis_request_tlast(req_tlast),
        .m_axis_request_tvalid(req_tvalid), .m_axis_request_tready(req_tready),
        .error_clear(error_clear), .error_sticky(error_sticky),
        .error_last_resp(error_last_resp), .error_count(error_count),
        .error_last_doorbell(error_last_doorbell)
    );

    // Request sink: random stalls, records every beat.
    logic [511:0] rx_data [0:31];
    logic [63:0]  rx_keep [0:31];
    logic         rx_last [0:31];
    logic [5:0]   rx_tid [0:31];
    integer       rx_n;
    integer       rx_packets;

    always @(negedge clk) req_tready = ($urandom % 4) != 0;

    always @(posedge clk) begin
        if (req_tvalid && req_tready) begin
            rx_data[rx_n] <= req_tdata;
            rx_keep[rx_n] <= req_tkeep;
            rx_last[rx_n] <= req_tlast;
            rx_tid[rx_n] <= req_tid;
            rx_n <= rx_n + 1;
            if (req_tlast) rx_packets <= rx_packets + 1;
        end
    end

    // Burst data for the next write burst, one 512-bit word per beat.
    logic [511:0] wbuf [0:15];
    logic [63:0]  wstrb_buf;

    function automatic logic [7:0] expect_byte(input integer index);
        expect_byte = 8'(index * 5 + 3);
    endfunction

    // Fill beats of a request of `bytes` bytes; bytes past the end are junk.
    task automatic fill_request(input integer bytes);
        integer b, j;
        begin
            for (b = 0; b < 16; b++) begin
                wbuf[b] = '0;
                for (j = 0; j < 64; j++) begin
                    if (b * 64 + j < bytes) wbuf[b][j*8 +: 8] = expect_byte(b * 64 + j);
                    else wbuf[b][j*8 +: 8] = 8'hEE;
                end
            end
        end
    endtask

    task automatic wait_cycles(input integer count);
        repeat (count) @(negedge clk);
    endtask

    // One AXI4 write burst of `beats` beats of 2**size bytes, random W gaps. Beat k
    // carries bytes k * 2**size .. of the lines wbuf[first..] (one line per 64 B).
    task automatic write_burst_sized(input logic [5:0] id, input logic [31:0] address,
                                     input integer beats, input integer first, input integer size,
                                     input logic [1:0] expected);
        integer k, timeout, offset;
        begin
            @(negedge clk);
            s_axi_awid = id;
            s_axi_awaddr = address;
            s_axi_awlen = 8'(beats - 1);
            s_axi_awsize = 3'(size);
            s_axi_awvalid = 1'b1;
            timeout = 0;
            do begin
                @(posedge clk);
                timeout = timeout + 1;
                assert (timeout < 1000) else $fatal(1, "AW at %h not accepted", address);
            end while (!s_axi_awready);
            @(negedge clk);
            s_axi_awvalid = 1'b0;

            for (k = 0; k < beats; k++) begin
                // Valid drops for a random gap, so a beat is taken only when driven.
                @(negedge clk);
                s_axi_wvalid = 1'b0;
                repeat ($urandom % 3) @(negedge clk);
                offset = int'(address % 64) + (k << size);
                s_axi_wdata = wbuf[first + offset / 64];
                s_axi_wstrb = size == 6 ? '1 : ((64'd1 << (1 << size)) - 64'd1) << (offset % 64);
                s_axi_wvalid = 1'b1;
                timeout = 0;
                do begin
                    @(posedge clk);
                    timeout = timeout + 1;
                    assert (timeout < 1000) else $fatal(1, "W beat %0d at %h stalled", k, address);
                end while (!s_axi_wready);
            end
            @(negedge clk);
            s_axi_wvalid = 1'b0;

            timeout = 0;
            do begin
                @(posedge clk);
                timeout = timeout + 1;
                assert (timeout < 1000) else $fatal(1, "B for %h missing", address);
            end while (!s_axi_bvalid);
            assert (s_axi_bid == id) else
                $fatal(1, "B id %0d, expected %0d", s_axi_bid, id);
            assert (s_axi_bresp == expected) else
                $fatal(1, "burst at %h: response %0d, expected %0d", address, s_axi_bresp, expected);
            @(negedge clk);
        end
    endtask

    task automatic write_burst(input logic [5:0] id, input logic [31:0] address,
                               input integer beats, input integer first,
                               input logic [1:0] expected);
        write_burst_sized(id, address, beats, first, 6, expected);
    endtask

    task automatic doorbell(input integer bytes, input logic [5:0] stream_id,
                            input logic [1:0] expected);
        begin
            wbuf[0] = '0;
            wbuf[0][12:0] = 13'(bytes);
            wbuf[0][21:16] = stream_id;
            write_burst(6'd3, DOORBELL, 1, 0, expected);
        end
    endtask

    // Waits for the sink to take one whole request of `beats` beats.
    task automatic wait_packet(input integer packets_before);
        integer timeout;
        begin
            timeout = 0;
            while (rx_packets == packets_before) begin
                @(negedge clk);
                timeout = timeout + 1;
                assert (timeout < 5000) else $fatal(1, "request not streamed");
            end
        end
    endtask

    // The received request must match the bytes written, beat by beat.
    task automatic check_packet(input integer bytes, input logic [5:0] stream_id,
                                input integer base);
        integer beats, i, j, bytes_in_beat;
        begin
            beats = (bytes + 63) / 64;
            assert (rx_n == base + beats) else
                $fatal(1, "received %0d beats, expected %0d", rx_n - base, beats);
            for (i = 0; i < beats; i++) begin
                bytes_in_beat = (i == beats - 1) ? bytes - 64 * i : 64;
                assert (rx_last[base + i] == (i == beats - 1)) else
                    $fatal(1, "beat %0d: tlast %0b", i, rx_last[base + i]);
                assert (rx_tid[base + i] == stream_id) else
                    $fatal(1, "beat %0d: tid %0d, expected %0d", i, rx_tid[base + i], stream_id);
                assert (rx_keep[base + i] == ((64'd1 << bytes_in_beat) - 64'd1) ||
                        (bytes_in_beat == 64 && rx_keep[base + i] == '1)) else
                    $fatal(1, "beat %0d: tkeep %h", i, rx_keep[base + i]);
                for (j = 0; j < bytes_in_beat; j++) begin
                    assert (rx_data[base + i][j*8 +: 8] == expect_byte(64 * i + j)) else
                        $fatal(1, "beat %0d byte %0d: %h", i, j, rx_data[base + i][j*8 +: 8]);
                end
            end
        end
    endtask

    integer base;
    integer pk;
    logic [1:0] dummy_resp;

    initial begin
        resetn = 1'b0;
        s_axi_awid = '0;
        s_axi_awaddr = '0;
        s_axi_awlen = '0;
        s_axi_awsize = 3'd6;
        s_axi_awvalid = 1'b0;
        s_axi_wdata = '0;
        s_axi_wstrb = '0;
        s_axi_wvalid = 1'b0;
        s_axi_bready = 1'b1;
        s_axi_rready = 1'b1;
        error_clear = 1'b0;
        rx_n = 0;
        rx_packets = 0;
        repeat (4) @(negedge clk);
        resetn = 1'b1;
        wait_cycles(4);

        // 1. 808 B request as one 13-beat burst, then the doorbell (stream 5).
        fill_request(D9_BYTES);
        base = rx_n;
        pk = rx_packets;
        write_burst(6'd1, 32'h0000_0000, 13, 0, RESP_OKAY);
        doorbell(D9_BYTES, 6'd5, RESP_OKAY);
        wait_packet(pk);
        check_packet(D9_BYTES, 6'd5, base);
        $display("burst 808 B: %0d beats, bytes and keep match", rx_n - base);

        // 2. 112 B request as single-beat bursts, written in reverse order.
        fill_request(D3_BYTES);
        base = rx_n;
        pk = rx_packets;
        write_burst(6'd2, 32'h0000_0040, 1, 1, RESP_OKAY);
        write_burst(6'd2, 32'h0000_0000, 1, 0, RESP_OKAY);
        doorbell(D3_BYTES, 6'd0, RESP_OKAY);
        wait_packet(pk);
        check_packet(D3_BYTES, 6'd0, base);
        $display("single-beat bursts, reverse order: 112 B match");

        // 3. Bursts that cross the window: beat at 0x7c0 and 0x800 both DECERR.
        //    The burst responds DECERR, the window counts two errors and the
        //    sticky flag is set; the window keeps the error until cleared.
        write_burst(6'd4, 32'h0000_07c0, 2, 0, RESP_DECERR);
        assert (error_sticky && error_count == 16'd2 && error_last_resp == RESP_DECERR) else
            $fatal(1, "error state after DECERR burst: sticky %0b count %0d",
                   error_sticky, error_count);
        @(negedge clk);
        error_clear = 1'b1;
        @(negedge clk);
        error_clear = 1'b0;
        assert (!error_sticky && error_count == 16'd0) else $fatal(1, "error clear failed");
        $display("DECERR burst: response and error count as expected");

        // 4. Refused doorbell: 12 of 13 beats, then the doorbell (SLVERR).
        //    The written beats are discarded; rewriting all 13 lands the request.
        fill_request(D9_BYTES);
        write_burst(6'd6, 32'h0000_0000, 12, 0, RESP_OKAY);
        doorbell(D9_BYTES, 6'd1, RESP_SLVERR);
        assert (error_sticky && error_last_resp == RESP_SLVERR &&
                error_last_doorbell == {10'd0, 6'd1, 3'd0, 13'(D9_BYTES)}) else
            $fatal(1, "doorbell refusal not recorded: %h", error_last_doorbell);
        @(negedge clk);
        error_clear = 1'b1;
        @(negedge clk);
        error_clear = 1'b0;
        fill_request(D9_BYTES);
        base = rx_n;
        pk = rx_packets;
        write_burst(6'd7, 32'h0000_0000, 13, 0, RESP_OKAY);
        doorbell(D9_BYTES, 6'd1, RESP_OKAY);
        wait_packet(pk);
        check_packet(D9_BYTES, 6'd1, base);
        $display("refused doorbell: SLVERR recorded, rewritten request lands");

        // 5. 808 B with each 64 B line as one burst of four 16 B beats, lines in reverse
        //    order (a write-combining line split by the PCIe path).
        fill_request(D9_BYTES);
        base = rx_n;
        pk = rx_packets;
        for (int line = 12; line >= 0; line--)
            write_burst_sized(6'd8, 32'(line * 64), 4, line, 4, RESP_OKAY);
        doorbell(D9_BYTES, 6'd2, RESP_OKAY);
        wait_packet(pk);
        check_packet(D9_BYTES, 6'd2, base);
        $display("16 B beats, lines in reverse order: 808 B match");

        // 6. 808 B as one burst of 208 beats of 4 B (a string copy).
        fill_request(D9_BYTES);
        base = rx_n;
        pk = rx_packets;
        write_burst_sized(6'd9, 32'h0000_0000, 208, 0, 2, RESP_OKAY);
        doorbell(D9_BYTES, 6'd3, RESP_OKAY);
        wait_packet(pk);
        check_packet(D9_BYTES, 6'd3, base);
        $display("4 B beats in one burst: 808 B match");

        // 7. One 16 B piece missing: the doorbell is refused and the pieces are discarded.
        fill_request(D9_BYTES);
        for (int line = 0; line < 13; line++)
            write_burst_sized(6'd10, 32'(line * 64), line == 7 ? 3 : 4, line, 4, RESP_OKAY);
        doorbell(D9_BYTES, 6'd4, RESP_SLVERR);
        assert (error_sticky && error_last_resp == RESP_SLVERR) else $fatal(1, "missing piece not refused");
        @(negedge clk);
        error_clear = 1'b1;
        @(negedge clk);
        error_clear = 1'b0;
        // Only the missing piece (the last 16 B of line 7), then the doorbell: refused, since
        // the other pieces were discarded.
        write_burst_sized(6'd11, 32'(7 * 64 + 48), 1, 7, 4, RESP_OKAY);
        doorbell(D9_BYTES, 6'd4, RESP_SLVERR);
        @(negedge clk);
        error_clear = 1'b1;
        @(negedge clk);
        error_clear = 1'b0;
        $display("missing 16 B piece: doorbell refused, pieces discarded");

        wait_cycles(20);
        $display("r5_request_window_axi_tb: PASS");
        $finish;
    end
endmodule
