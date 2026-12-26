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

// Host posted request window into the R5 provider packet queue and its packet
// mover. The host writes each request as 64 B beats and a doorbell; the mover
// pushes the packet into R5 TCM, where it must match the request byte for byte.
// REQUEST_WINDOW=0 builds the feature-off provider: the request stream is driven
// directly, as the host DMA path does, and the feature bit is clear.
module r5_request_window_tb #(
    parameter integer REQUEST_WINDOW = 1,
    // Width of one host window write: 512 (one beat per write) or 64 (split beats).
    parameter integer HOST_BITS = 512
);
    localparam logic [31:0] TCM = 32'hffe0_0000;
    localparam logic [31:0] RX_BUFFER = 32'hffe2_1000;
    localparam logic [31:0] RX_DESCRIPTOR = 32'hffe2_0f00;
    localparam logic [31:0] DOORBELL = 32'h0000_0400;
    localparam integer D9_BYTES = 808;
    localparam integer D3_BYTES = 112;

    logic clk = 1'b0;
    always #2 clk = ~clk;

    logic resetn;
    logic selected;
    logic [31:0] active_generation;
    logic available, healthy, idle, fault;
    logic [31:0] endpoint_generation;
    logic [15:0] firmware_runtime_abi, firmware_abi_id;
    logic [255:0] firmware_image_identity;

    logic [15:0] awaddr;
    logic awvalid, awready;
    logic [31:0] wdata;
    logic wvalid, wready;
    logic [1:0] bresp;
    logic bvalid, bready;
    logic [15:0] araddr;
    logic arvalid, arready;
    logic [31:0] rdata;
    logic [1:0] rresp;
    logic rvalid, rready;

    // Host window (AXI4, one 64 B beat per write).
    logic [31:0] hw_awaddr;
    logic hw_awvalid, hw_awready;
    logic [511:0] hw_wdata;
    logic [63:0] hw_wstrb;
    logic hw_wvalid, hw_wready;
    logic [1:0] hw_bresp;
    logic hw_bvalid, hw_bready;

    // Request stream from the TB (the H2C path). With the window enabled the queue
    // ignores it; the host writes the window instead.
    logic [511:0] request_tdata;
    logic [63:0] request_tkeep;
    logic [5:0] request_tid;
    logic request_tlast, request_tvalid, request_tready;
    logic [31:0] request_generation;

    logic skip_last_word = 1'b0;

    logic [511:0] response_tdata;
    logic [63:0] response_tkeep;
    logic [5:0] response_tid;
    logic response_tlast, response_tvalid, response_tready;
    logic [31:0] response_generation;

    logic [31:0] m_awaddr, m_araddr;
    logic [7:0] m_awlen, m_arlen;
    logic [2:0] m_awsize, m_arsize, m_awprot, m_arprot;
    logic [1:0] m_awburst, m_arburst;
    logic [3:0] m_awcache, m_arcache;
    logic m_awvalid, m_awready, m_arvalid, m_arready;
    logic [127:0] m_wdata, m_rdata;
    logic [15:0] m_wstrb;
    logic m_wlast, m_wvalid, m_wready;
    logic [1:0] m_bresp, m_rresp;
    logic m_bvalid, m_bready, m_rlast, m_rvalid, m_rready;

    r5_packet_queue_provider #(
        .QUEUE_DEPTH(4),
        .MMIO_TIMEOUT_CYCLES(32),
        .MOVER_ENABLE(1),
        .MOVER_DATA_BITS(128),
        .REQUEST_WINDOW(REQUEST_WINDOW),
        .REQUEST_WINDOW_HOST_BITS(HOST_BITS)
    ) dut (
        .aclk(clk), .aresetn(resetn),
        .provider_selected(selected), .provider_quiesce(1'b0),
        .provider_abort(1'b0), .management_recover(1'b0),
        .active_generation(active_generation),
        .provider_available(available), .provider_healthy(healthy),
        .provider_idle(idle), .provider_fault(fault),
        .endpoint_generation(endpoint_generation),
        .firmware_runtime_abi(firmware_runtime_abi), .firmware_abi_id(firmware_abi_id),
        .firmware_image_identity(firmware_image_identity),
        .s_axi_awaddr(awaddr), .s_axi_awprot(3'b000), .s_axi_awvalid(awvalid),
        .s_axi_awready(awready), .s_axi_wdata(wdata), .s_axi_wstrb(4'hf),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready), .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid), .s_axi_bready(bready), .s_axi_araddr(araddr),
        .s_axi_arprot(3'b000), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid),
        .s_axi_rready(rready),
        .s_axis_request_tdata(request_tdata), .s_axis_request_tkeep(request_tkeep),
        .s_axis_request_tid(request_tid), .s_axis_request_tlast(request_tlast),
        .s_axis_request_tvalid(request_tvalid), .s_axis_request_tready(request_tready),
        .s_axis_request_generation(request_generation),
        .m_axis_response_tdata(response_tdata), .m_axis_response_tkeep(response_tkeep),
        .m_axis_response_tid(response_tid), .m_axis_response_tlast(response_tlast),
        .m_axis_response_tvalid(response_tvalid), .m_axis_response_tready(response_tready),
        .m_axis_response_generation(response_generation),
        .provider_mmio_generation(), .provider_mmio_awaddr(), .provider_mmio_awprot(),
        .provider_mmio_awvalid(), .provider_mmio_awready(1'b0), .provider_mmio_wdata(),
        .provider_mmio_wstrb(), .provider_mmio_wvalid(), .provider_mmio_wready(1'b0),
        .provider_mmio_bresp(2'b00), .provider_mmio_bvalid(1'b0), .provider_mmio_bready(),
        .provider_mmio_araddr(), .provider_mmio_arprot(), .provider_mmio_arvalid(),
        .provider_mmio_arready(1'b0), .provider_mmio_rdata(64'd0), .provider_mmio_rresp(2'b00),
        .provider_mmio_rvalid(1'b0), .provider_mmio_rready(),
        .m_axi_mover_awaddr(m_awaddr), .m_axi_mover_awlen(m_awlen),
        .m_axi_mover_awsize(m_awsize), .m_axi_mover_awburst(m_awburst),
        .m_axi_mover_awcache(m_awcache), .m_axi_mover_awprot(m_awprot),
        .m_axi_mover_awvalid(m_awvalid), .m_axi_mover_awready(m_awready),
        .m_axi_mover_wdata(m_wdata), .m_axi_mover_wstrb(m_wstrb),
        .m_axi_mover_wlast(m_wlast), .m_axi_mover_wvalid(m_wvalid),
        .m_axi_mover_wready(m_wready), .m_axi_mover_bresp(m_bresp),
        .m_axi_mover_bvalid(m_bvalid), .m_axi_mover_bready(m_bready),
        .m_axi_mover_araddr(m_araddr), .m_axi_mover_arlen(m_arlen),
        .m_axi_mover_arsize(m_arsize), .m_axi_mover_arburst(m_arburst),
        .m_axi_mover_arcache(m_arcache), .m_axi_mover_arprot(m_arprot),
        .m_axi_mover_arvalid(m_arvalid), .m_axi_mover_arready(m_arready),
        .m_axi_mover_rdata(m_rdata), .m_axi_mover_rresp(m_rresp),
        .m_axi_mover_rlast(m_rlast), .m_axi_mover_rvalid(m_rvalid),
        .m_axi_mover_rready(m_rready),
        .request_window_awaddr(hw_awaddr), .request_window_awvalid(hw_awvalid),
        .request_window_awready(hw_awready), .request_window_wdata(hw_wdata[HOST_BITS-1:0]),
        .request_window_wstrb(hw_wstrb[HOST_BITS/8-1:0]), .request_window_wvalid(hw_wvalid),
        .request_window_wready(hw_wready), .request_window_bresp(hw_bresp),
        .request_window_bvalid(hw_bvalid), .request_window_bready(hw_bready)
    );

    // ---------------------------------------------------------------- TCM model
    // Single-outstanding AXI4 slave over the R5 TCM window (256 KB). Other
    // addresses answer DECERR.
    logic [7:0] tcm [0:262143];
    logic [31:0] wr_address;
    integer wr_left = 0;
    logic wr_active = 1'b0;
    logic wr_bvalid = 1'b0;
    logic [1:0] wr_response;
    logic [31:0] rd_address;
    integer rd_left = 0;
    logic rd_active = 1'b0;

    function automatic logic in_tcm(input logic [31:0] address);
        in_tcm = address >= TCM && address < TCM + 32'd262144;
    endfunction

    assign m_awready = !wr_active && !wr_bvalid;
    assign m_wready = wr_active && !wr_bvalid;
    assign m_bvalid = wr_bvalid;
    assign m_bresp = wr_response;
    assign m_arready = !rd_active;
    assign m_rvalid = rd_active;
    assign m_rlast = rd_active && rd_left == 1;
    assign m_rresp = rd_active ? (in_tcm(rd_address) ? 2'b00 : 2'b11) : 2'b00;
    assign m_rdata = rd_active ? {tcm[rd_address-TCM+15], tcm[rd_address-TCM+14],
                                   tcm[rd_address-TCM+13], tcm[rd_address-TCM+12],
                                   tcm[rd_address-TCM+11], tcm[rd_address-TCM+10],
                                   tcm[rd_address-TCM+9], tcm[rd_address-TCM+8],
                                   tcm[rd_address-TCM+7], tcm[rd_address-TCM+6],
                                   tcm[rd_address-TCM+5], tcm[rd_address-TCM+4],
                                   tcm[rd_address-TCM+3], tcm[rd_address-TCM+2],
                                   tcm[rd_address-TCM+1], tcm[rd_address-TCM+0]} : 128'd0;

    always @(posedge clk) begin
        integer j;
        if (!resetn) begin
            wr_active <= 1'b0;
            wr_bvalid <= 1'b0;
            rd_active <= 1'b0;
        end else begin
            if (m_awvalid && m_awready) begin
                assert(m_awlen == 8'd0 || m_awburst == 2'b01) else $fatal(1, "mover burst type");
                wr_address <= m_awaddr;
                wr_left <= m_awlen + 1;
                wr_active <= 1'b1;
                wr_response <= 2'b00;
            end
            if (m_wvalid && m_wready) begin
                for (j = 0; j < 16; j = j + 1)
                    if (m_wstrb[j]) begin
                        if (in_tcm(wr_address + j)) tcm[wr_address - TCM + j] <= m_wdata[j*8 +: 8];
                        else wr_response <= 2'b11;
                    end
                wr_address <= wr_address + 16;
                wr_left <= wr_left - 1;
                if (m_wlast) begin
                    wr_active <= 1'b0;
                    wr_bvalid <= 1'b1;
                end
            end
            if (wr_bvalid && m_bready) wr_bvalid <= 1'b0;
            if (m_arvalid && m_arready) begin
                rd_address <= m_araddr;
                rd_left <= m_arlen + 1;
                rd_active <= 1'b1;
            end
            if (rd_active && m_rready) begin
                rd_address <= rd_address + 16;
                rd_left <= rd_left - 1;
                if (rd_left == 1) rd_active <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------------- TB helpers
    integer index;
    logic [31:0] value;

    task automatic wait_cycles(input integer count);
        repeat (count) @(posedge clk);
    endtask

    task automatic axil_write(input logic [15:0] address, input logic [31:0] data,
                              input logic [1:0] expected);
        integer timeout;
        begin
            @(negedge clk);
            awaddr = address;
            awvalid = 1'b1;
            timeout = 0;
            while (!awready && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            @(negedge clk);
            awvalid = 1'b0;
            wdata = data;
            wvalid = 1'b1;
            timeout = 0;
            while (!wready && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            @(negedge clk);
            wvalid = 1'b0;
            bready = 1'b1;
            timeout = 0;
            while (!bvalid && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(bvalid && bresp == expected) else $fatal(1, "write %h: response %0d", address, bresp);
            @(negedge clk);
            bready = 1'b0;
        end
    endtask

    task automatic axil_read(input logic [15:0] address, output logic [31:0] data);
        integer timeout;
        begin
            @(negedge clk);
            araddr = address;
            arvalid = 1'b1;
            timeout = 0;
            while (!arready && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            @(negedge clk);
            arvalid = 1'b0;
            rready = 1'b1;
            timeout = 0;
            while (!rvalid && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(rvalid && rresp == 2'b00) else $fatal(1, "read %h", address);
            data = rdata;
            @(negedge clk);
            rready = 1'b0;
        end
    endtask

    // One host write beat. The write is accepted at a rising edge (ready sampled
    // after the valid is set), then the response is awaited.
    task automatic host_write(input logic [31:0] address, input logic [511:0] data,
                              input logic [63:0] strobe, input logic [1:0] expected);
        integer timeout;
        begin
            @(negedge clk);
            hw_awaddr = address;
            hw_wdata = data;
            hw_wstrb = strobe;
            hw_awvalid = 1'b1;
            hw_wvalid = 1'b1;
            hw_bready = 1'b1;
            #1;
            timeout = 0;
            while (!(hw_awready && hw_wready)) begin
                @(negedge clk);
                #1;
                timeout = timeout + 1;
                assert(timeout < 10000) else $fatal(1, "host write %h stalled", address);
            end
            @(negedge clk);
            hw_awvalid = 1'b0;
            hw_wvalid = 1'b0;
            timeout = 0;
            while (!hw_bvalid) begin
                @(negedge clk);
                timeout = timeout + 1;
                assert(timeout < 10000) else $fatal(1, "host write %h: no response", address);
            end
            assert(hw_bresp == expected) else
                $fatal(1, "host write %h: response %0d, expected %0d", address, hw_bresp, expected);
            @(negedge clk);
            hw_bready = 1'b0;
        end
    endtask

    function automatic logic [511:0] doorbell_word(input integer bytes, input logic [5:0] id);
        doorbell_word = 512'(bytes) | (512'(id) << 16);
    endfunction

    function automatic logic [7:0] pkt_byte(input integer seed, input integer index);
        pkt_byte = 8'((index * 7) + (seed * 13) + 1) ^ 8'(index >> 3);
    endfunction

    // Writes a packet of `bytes` as 64 B beats in the order given by `reverse`,
    // then the doorbell. Bytes past the packet end are zero.
    task automatic send_window_request(input integer seed, input integer bytes,
                                       input logic [5:0] id, input logic reverse,
                                       input integer beats_to_write, input logic [1:0] expected);
        integer beat;
        integer lane;
        integer word;
        integer position;
        integer words_per_beat;
        logic [511:0] data;
        logic [63:0] strobe;
        begin
            words_per_beat = 512 / HOST_BITS;
            strobe = (64'd1 << (HOST_BITS / 8)) - 64'd1;
            for (beat = 0; beat < beats_to_write; beat = beat + 1) begin
                position = reverse ? beats_to_write - 1 - beat : beat;
                for (lane = 0; lane < 64; lane = lane + 1)
                    data[lane*8 +: 8] = (position*64 + lane) < bytes ?
                                        pkt_byte(seed, position*64 + lane) : 8'd0;
                // Split beats: each word is one host write, in ascending order.
                for (word = 0; word < words_per_beat; word = word + 1)
                    if (!(skip_last_word && beat == beats_to_write - 1 && word == words_per_beat - 1))
                        host_write(32'(position * 64 + word * (HOST_BITS / 8)),
                                   data >> (word * HOST_BITS), strobe, 2'b00);
            end
            host_write(DOORBELL, doorbell_word(bytes, id), strobe, expected);
        end
    endtask

    // Writes a packet of `bytes` as pieces of `piece` bytes (4, 16 or 64; at most one host
    // word) in a shuffled order, then the doorbell. `skip` >= 0 leaves out that piece.
    task automatic send_window_pieces(input integer seed, input integer bytes, input logic [5:0] id,
                                      input integer piece, input integer shuffle, input integer skip,
                                      input logic [1:0] expected);
        integer n, k, j, t, offset, beat, word, lane, word_bytes, size;
        integer order [0:255];
        logic [511:0] data;
        logic [63:0] strobe;
        begin
            word_bytes = HOST_BITS / 8;
            size = piece < word_bytes ? piece : word_bytes;
            n = ((bytes + 63) / 64) * 64 / size;
            for (k = 0; k < n; k++) order[k] = k;
            for (k = n - 1; k > 0; k--) begin
                j = (k * 7919 + shuffle * 104729) % (k + 1);
                t = order[k];
                order[k] = order[j];
                order[j] = t;
            end
            for (k = 0; k < n; k++) begin
                if (order[k] == skip) continue;
                offset = order[k] * size;
                beat = offset / 64;
                for (lane = 0; lane < 64; lane = lane + 1)
                    data[lane*8 +: 8] = (beat*64 + lane) < bytes ? pkt_byte(seed, beat*64 + lane) : 8'd0;
                word = (offset % 64) / word_bytes;
                strobe = ((64'd1 << size) - 64'd1) << (offset % word_bytes);
                host_write(32'(offset), data >> (word * HOST_BITS), strobe, 2'b00);
            end
            host_write(DOORBELL, doorbell_word(bytes, id), (64'd1 << word_bytes) - 64'd1, expected);
        end
    endtask

    // Feature-off path: the request stream is driven as the host DMA path does.
    task automatic send_direct_request(input integer seed, input integer bytes, input logic [5:0] id);
        integer beat;
        integer lane;
        integer timeout;
        begin
            for (beat = 0; beat * 64 < bytes; beat = beat + 1) begin
                @(negedge clk);
                for (lane = 0; lane < 64; lane = lane + 1)
                    request_tdata[lane*8 +: 8] = beat*64 + lane < bytes ? pkt_byte(seed, beat*64 + lane) : 8'd0;
                request_tkeep = bytes - beat * 64 >= 64 ? ~64'd0 : (64'd1 << (bytes - beat * 64)) - 64'd1;
                request_tid = id;
                request_tlast = (beat + 1) * 64 >= bytes;
                request_tvalid = 1'b1;
                timeout = 0;
                do begin
                    @(posedge clk);
                    timeout = timeout + 1;
                end while (!request_tready && timeout < 1000);
                assert(timeout < 1000) else $fatal(1, "request stream stalled");
            end
            @(negedge clk);
            request_tvalid = 1'b0;
        end
    endtask

    task automatic arm_push;
        axil_write(16'h01cc, 32'd1, 2'b00);
    endtask

    task automatic wait_token(output logic [31:0] token);
        integer timeout;
        begin
            timeout = 0;
            while ({tcm[RX_DESCRIPTOR-TCM+3], tcm[RX_DESCRIPTOR-TCM+2],
                    tcm[RX_DESCRIPTOR-TCM+1], tcm[RX_DESCRIPTOR-TCM]} == 32'd0 && timeout < 20000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 20000) else $fatal(1, "RX token never written");
            token = {tcm[RX_DESCRIPTOR-TCM+3], tcm[RX_DESCRIPTOR-TCM+2],
                     tcm[RX_DESCRIPTOR-TCM+1], tcm[RX_DESCRIPTOR-TCM]};
        end
    endtask

    task automatic clear_token;
        for (index = 0; index < 4; index = index + 1) tcm[RX_DESCRIPTOR-TCM+index] = 8'd0;
    endtask

    task automatic check_landed(input integer seed, input integer bytes);
        integer k;
        logic [31:0] info;
        begin
            for (k = 0; k < bytes; k = k + 1)
                assert(tcm[RX_BUFFER-TCM+k] == pkt_byte(seed, k))
                    else $fatal(1, "pushed request byte %0d: %h, expected %h (seed %0d, %0d B)",
                                k, tcm[RX_BUFFER-TCM+k], pkt_byte(seed, k), seed, bytes);
            info = {tcm[RX_DESCRIPTOR-TCM+7], tcm[RX_DESCRIPTOR-TCM+6],
                    tcm[RX_DESCRIPTOR-TCM+5], tcm[RX_DESCRIPTOR-TCM+4]};
            assert(info[12:0] == bytes) else $fatal(1, "descriptor length for %0d B", bytes);
        end
    endtask

    // Sets the sentinel bytes after the packet end; a push past the end would change them.
    task automatic fill_sentinel(input integer bytes);
        for (index = 0; index < 64; index = index + 1) tcm[RX_BUFFER-TCM+bytes+index] = 8'ha5;
    endtask

    task automatic check_sentinel(input integer bytes);
        for (index = 0; index < 64; index = index + 1)
            assert(tcm[RX_BUFFER-TCM+bytes+index] == 8'ha5) else
                $fatal(1, "push wrote past the packet end at %0d", bytes + index);
    endtask

    task automatic check_window_requests;
        logic [31:0] token;
        logic [31:0] token_first;
        begin
            // d9 record: 808 B, 13 beats, in order, arm first.
            clear_token();
            fill_sentinel(D9_BYTES);
            arm_push();
            send_window_request(1, D9_BYTES, 6'd9, 1'b0, 13, 2'b00);
            wait_token(token);
            check_landed(1, D9_BYTES);
            check_sentinel(D9_BYTES);
            $display("d9 808 B request landed byte-exact");

            // d3 record: 112 B, 2 beats, beats written in reverse order (any order is allowed).
            clear_token();
            fill_sentinel(D3_BYTES);
            arm_push();
            send_window_request(2, D3_BYTES, 6'd3, 1'b1, 2, 2'b00);
            wait_token(token);
            check_landed(2, D3_BYTES);
            check_sentinel(D3_BYTES);
            $display("d3 112 B request landed byte-exact");

            // Back-to-back: two requests queued before the mover pushes either.
            clear_token();
            arm_push();
            send_window_request(3, D9_BYTES, 6'd9, 1'b0, 13, 2'b00);
            send_window_request(4, D3_BYTES, 6'd3, 1'b0, 2, 2'b00);
            wait_token(token_first);
            check_landed(3, D9_BYTES);
            clear_token();
            arm_push();
            wait_token(token);
            check_landed(4, D3_BYTES);
            assert(token != token_first) else $fatal(1, "back-to-back tokens did not advance");
            $display("back-to-back 808 B and 112 B requests landed in order");

            // Doorbell before all data: beat 12 is missing, so the doorbell is refused
            // and the written beats are discarded. Nothing is pushed.
            clear_token();
            fill_sentinel(D9_BYTES);
            arm_push();
            skip_last_word = 1'b1;
            send_window_request(5, D9_BYTES, 6'd9, 1'b0, 13, 2'b10);
            skip_last_word = 1'b0;
            check_error_register(1'b1, 2'b10, 1, 32'h0009_0328);
            wait_cycles(300);
            assert({tcm[RX_DESCRIPTOR-TCM+3], tcm[RX_DESCRIPTOR-TCM+2],
                    tcm[RX_DESCRIPTOR-TCM+1], tcm[RX_DESCRIPTOR-TCM]} == 32'd0)
                else $fatal(1, "early doorbell pushed a request");
            send_window_request(5, D9_BYTES, 6'd9, 1'b0, 13, 2'b00);
            wait_token(token);
            check_landed(5, D9_BYTES);
            check_error_register(1'b1, 2'b10, 1, 32'h0009_0328);
            // Clear-on-write: a write to the error register clears the sticky flag and count.
            axil_write(16'h01e0, 32'd0, 2'b00);
            check_error_register(1'b0, 2'b10, 0, 32'h0);
            $display("early doorbell refused with SLVERR; the rewritten request landed");

            // Out-of-range and malformed writes: DECERR beyond the window, SLVERR for a
            // partial 4-byte group, no strobe, and a zero-length doorbell. Nothing changes.
            host_write(32'h0000_0800, {64{8'hee}}, 64'hf, 2'b11);
            host_write(32'h0000_0410, {64{8'hee}}, 64'hf, 2'b11);
            host_write(32'h0000_0000, {64{8'hee}}, 64'h7, 2'b10);
            host_write(32'h0000_0000, {64{8'hee}}, 64'h0, 2'b10);
            host_write(DOORBELL, 512'd0, 64'hf, 2'b10);
            check_error_register(1'b1, 2'b10, 5, 32'h0);
            clear_token();
            fill_sentinel(D3_BYTES);
            arm_push();
            send_window_request(6, D3_BYTES, 6'd3, 1'b0, 2, 2'b00);
            wait_token(token);
            check_landed(6, D3_BYTES);
            $display("out-of-range and malformed writes refused; the next request landed");

            // 808 B as 4 B, 16 B and 64 B pieces (at most one host word each), shuffled.
            foreach_piece(4, 21);
            foreach_piece(16, 22);
            foreach_piece(64, 23);

            // One 4 B piece missing: the doorbell is refused, the pieces are discarded, and
            // a second doorbell without data is refused too. A full write then lands.
            axil_write(16'h01e0, 32'd0, 2'b00);
            clear_token();
            arm_push();
            send_window_pieces(24, D9_BYTES, 6'd9, 4, 5, 77, 2'b10);
            // Only the missing piece (bytes 308..311 of beat 4), then the doorbell: refused,
            // since the other pieces were discarded.
            begin
                logic [511:0] piece_data;
                for (index = 0; index < 64; index = index + 1) piece_data[index*8 +: 8] = pkt_byte(24, 256 + index);
                host_write(32'd308, piece_data >> ((52 / (HOST_BITS / 8)) * HOST_BITS),
                           64'hf << (52 % (HOST_BITS / 8)), 2'b00);
            end
            host_write(DOORBELL, doorbell_word(D9_BYTES, 6'd9), 64'hf, 2'b10);
            check_error_register(1'b1, 2'b10, 2, 32'h0009_0328);
            wait_cycles(300);
            assert({tcm[RX_DESCRIPTOR-TCM+3], tcm[RX_DESCRIPTOR-TCM+2],
                    tcm[RX_DESCRIPTOR-TCM+1], tcm[RX_DESCRIPTOR-TCM]} == 32'd0)
                else $fatal(1, "doorbell with a missing piece pushed a request");
            send_window_pieces(25, D9_BYTES, 6'd9, 16, 6, -1, 2'b00);
            wait_token(token);
            check_landed(25, D9_BYTES);
            axil_write(16'h01e0, 32'd0, 2'b00);
            $display("missing 4 B piece: doorbell refused, pieces discarded; the next request landed");

            // A stray piece in a beat past the byte count: the doorbell is refused.
            clear_token();
            arm_push();
            host_write(32'h0000_0140, {64{8'h5a}}, 64'hf, 2'b00);
            send_window_pieces(26, D3_BYTES, 6'd3, 16, 7, -1, 2'b10);
            check_error_register(1'b1, 2'b10, 1, 32'h0003_0070);
            axil_write(16'h01e0, 32'd0, 2'b00);
            send_window_pieces(27, D3_BYTES, 6'd3, 16, 8, -1, 2'b00);
            wait_token(token);
            check_landed(27, D3_BYTES);
            $display("stray piece past the byte count: doorbell refused; the next request landed");
        end
    endtask

    task automatic foreach_piece(input integer piece, input integer seed);
        logic [31:0] token;
        begin
            clear_token();
            fill_sentinel(D9_BYTES);
            arm_push();
            send_window_pieces(seed, D9_BYTES, 6'd9, piece, seed, -1, 2'b00);
            wait_token(token);
            check_landed(seed, D9_BYTES);
            check_sentinel(D9_BYTES);
            $display("808 B as %0d B pieces, shuffled: byte-exact", piece < HOST_BITS / 8 ? piece : HOST_BITS / 8);
        end
    endtask

    task automatic check_error_register(input logic sticky, input logic [1:0] code,
                                        input integer count, input logic [31:0] doorbell);
        logic [31:0] value;
        begin
            axil_read(16'h01e0, value);
            assert(value[8] == sticky && value[1:0] == code)
                else $fatal(1, "error register %h, expected sticky %0d code %0d", value, sticky, code);
            axil_read(16'h01e4, value);
            assert(value == count) else $fatal(1, "error count %0d, expected %0d", value, count);
            if (doorbell != 0) begin
                axil_read(16'h01e8, value);
                assert(value == doorbell) else $fatal(1, "last doorbell %h", value);
            end
        end
    endtask

    task automatic check_feature_off;
        logic [31:0] feature;
        logic [31:0] token;
        begin
            axil_read(16'h0158, feature);
            assert(feature[4] == 1'b0) else $fatal(1, "feature bit set without the window");
            clear_token();
            fill_sentinel(D9_BYTES);
            arm_push();
            send_direct_request(1, D9_BYTES, 6'd9);
            wait_token(token);
            check_landed(1, D9_BYTES);
            check_sentinel(D9_BYTES);
            $display("feature off: direct request stream landed byte-exact");
        end
    endtask

    initial begin
        resetn = 1'b0;
        selected = 1'b0;
        active_generation = 32'd0;
        request_generation = 32'd0;
        awvalid = 1'b0;
        wvalid = 1'b0;
        bready = 1'b0;
        arvalid = 1'b0;
        rready = 1'b0;
        hw_awvalid = 1'b0;
        hw_wvalid = 1'b0;
        hw_bready = 1'b0;
        hw_awaddr = '0;
        hw_wdata = '0;
        hw_wstrb = '0;
        request_tvalid = 1'b0;
        request_tdata = '0;
        request_tkeep = '0;
        request_tid = '0;
        request_tlast = 1'b0;
        for (index = 0; index < 262144; index = index + 1) tcm[index] = 8'h00;
        wait_cycles(5);
        resetn = 1'b1;
        wait_cycles(3);

        axil_read(16'h0158, value);
        assert(value == (REQUEST_WINDOW != 0 ? 32'h8000_0017 : 32'h8000_0007))
            else $fatal(1, "feature word %h", value);
        axil_write(16'h0040, 32'd1, 2'b00);
        axil_write(16'h0044, 32'd1, 2'b00);
        for (index = 0; index < 8; index = index + 1)
            axil_write(16'h0048 + index * 4, 32'h5000_0000 + index, 2'b00);
        axil_write(16'h0068, 32'h4944_454e, 2'b00);
        axil_write(16'h0034, 32'd1, 2'b00);
        active_generation = 32'd9;
        request_generation = 32'd9;
        selected = 1'b1;
        wait_cycles(3);
        axil_write(16'h001c, 32'd9, 2'b00);
        axil_write(16'h01c0, RX_BUFFER, 2'b00);
        axil_write(16'h01c4, 32'd832, 2'b00);
        axil_write(16'h01c8, RX_DESCRIPTOR, 2'b00);
        axil_write(16'h01d0, RX_BUFFER, 2'b00);

        if (REQUEST_WINDOW != 0) check_window_requests();
        else check_feature_off();

        wait_cycles(10);
        assert(idle) else $fatal(1, "provider not idle at the end");
        $display("r5_request_window_tb: PASS");
        $finish;
    end

    initial begin
        #20ms;
        $fatal(1, "r5_request_window_tb: timeout");
    end
endmodule
