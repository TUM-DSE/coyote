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

// R5 provider packet mover against an AXI slave memory with the R5 TCM and OCM
// windows. The register path is the reference: a pushed request must equal the
// words the register path reads, and a pulled response must leave the provider
// beat for beat as the same response staged through the registers.
module r5_provider_mover_tb #(
    parameter integer MOVER_BITS = 128,
    parameter integer READ_LATENCY = 24,
    parameter integer WRITE_LATENCY = 24,
    parameter integer RANDOM_STALLS = 1,
    parameter integer RX_SUMMARY = 0,
    parameter integer SHORT_PULL = 1
);
    localparam integer MB = MOVER_BITS / 8;
    localparam logic [31:0] TCM = 32'hffe0_0000;
    localparam logic [31:0] OCM = 32'hfffc_0000;
    localparam logic [31:0] RX_BUFFER = 32'hffe2_1000;
    localparam logic [31:0] RX_DESCRIPTOR = 32'hffe2_0f00;
    localparam logic [31:0] TX_COMPLETION = 32'hffe2_0f80;
    localparam integer REQUEST_BYTES = 808;
    localparam integer RESPONSE_BYTES = 3566;

    logic clk = 1'b0;
    always #2 clk = ~clk;

    logic resetn;
    logic selected;
    logic quiesce;
    logic abort_provider;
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

    logic [511:0] request_tdata;
    logic [63:0] request_tkeep;
    logic [5:0] request_tid;
    logic request_tlast, request_tvalid, request_tready;
    logic [31:0] request_generation;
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
    logic [MOVER_BITS-1:0] m_wdata, m_rdata;
    logic [MB-1:0] m_wstrb;
    logic m_wlast, m_wvalid, m_wready;
    logic [1:0] m_bresp, m_rresp;
    logic m_bvalid, m_bready, m_rlast, m_rvalid, m_rready;

    r5_packet_queue_provider #(
        .QUEUE_DEPTH(4),
        .MMIO_TIMEOUT_CYCLES(32),
        .MOVER_ENABLE(1),
        .MOVER_DATA_BITS(MOVER_BITS),
        .MOVER_RX_SUMMARY(RX_SUMMARY),
        .MOVER_SHORT_PULL(SHORT_PULL)
    ) dut (
        .aclk(clk), .aresetn(resetn),
        .provider_selected(selected), .provider_quiesce(quiesce),
        .provider_abort(abort_provider), .management_recover(1'b0),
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
        .m_axi_mover_rready(m_rready)
    );

    // ---------------------------------------------------------------- memory model
    // TCM (256 KB at 0xffe00000) and OCM (256 KB at 0xfffc0000). Other addresses
    // answer DECERR, as the static interconnect does. An address in error_page
    // answers SLVERR. Bursts must be INCR, full width, aligned, and stay in 4 KB.
    logic [7:0] tcm [0:262143];
    logic [7:0] ocm [0:262143];
    logic [31:0] error_page = 32'h0;
    logic memory_hold = 1'b0;
    longint unsigned cycle = 0;
    longint unsigned token_write_cycle = 0;
    longint unsigned completion_write_cycle = 0;
    integer max_outstanding_writes = 0;
    integer max_outstanding_reads = 0;
    logic [15:0] lfsr = 16'h1;

    function automatic logic in_memory(input logic [31:0] address);
        in_memory = (address >= TCM && 33'(address) < 33'(TCM) + 33'h40000) ||
                    (address >= OCM && 33'(address) < 33'(OCM) + 33'h40000);
    endfunction

    function automatic logic [7:0] memory_byte(input logic [31:0] address);
        memory_byte = address >= OCM ? ocm[address - OCM] : tcm[address - TCM];
    endfunction

    task automatic set_memory_byte(input logic [31:0] address, input logic [7:0] value);
        if (address >= OCM) ocm[address - OCM] = value;
        else tcm[address - TCM] = value;
    endtask

    function automatic logic [31:0] memory_word(input logic [31:0] address);
        memory_word = {memory_byte(address + 3), memory_byte(address + 2),
                       memory_byte(address + 1), memory_byte(address)};
    endfunction

    task automatic check_burst(input logic [31:0] address, input logic [7:0] len,
                               input logic [2:0] size, input logic [1:0] burst);
        assert(burst == 2'b01 && size == $clog2(MB) && address % MB == 0 &&
               (address & 32'hfffff000) == ((address + (len + 1) * MB - 1) & 32'hfffff000) &&
               len < 16)
            else $fatal(1, "illegal mover burst at %h len %0d", address, len);
    endtask

    logic [31:0] aw_queue_address [$];
    logic [8:0] aw_queue_beats [$];
    logic [1:0] b_queue [$];
    longint unsigned b_due [$];
    logic [31:0] ar_queue_address [$];
    logic [8:0] ar_queue_beats [$];
    longint unsigned ar_due [$];
    logic [31:0] w_address;
    integer w_beats_left = 0;
    logic [1:0] w_response;
    logic [31:0] r_address;
    integer r_beats_left = 0;
    logic [1:0] r_response;

    always_comb begin
        m_awready = !memory_hold && (RANDOM_STALLS == 0 || lfsr[0] || lfsr[5]);
        m_wready = !memory_hold && (w_beats_left != 0 || aw_queue_address.size() != 0) &&
                   (RANDOM_STALLS == 0 || lfsr[1] || lfsr[6]);
        m_arready = !memory_hold && (RANDOM_STALLS == 0 || lfsr[2] || lfsr[7]);
    end

    always @(posedge clk) begin
        integer j;
        integer outstanding;
        logic [31:0] address;
        cycle <= cycle + 1;
        lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
        if (!resetn) begin
            m_bvalid <= 1'b0;
            m_rvalid <= 1'b0;
        end else begin
            if (m_awvalid && m_awready) begin
                check_burst(m_awaddr, m_awlen, m_awsize, m_awburst);
                aw_queue_address.push_back(m_awaddr);
                aw_queue_beats.push_back(9'(m_awlen) + 9'd1);
            end
            if (m_wvalid && m_wready) begin
                if (w_beats_left == 0) begin
                    w_address = aw_queue_address.pop_front();
                    w_beats_left = aw_queue_beats.pop_front();
                    w_response = 2'b00;
                end
                for (j = 0; j < MB; j = j + 1) begin
                    address = w_address + j;
                    if (!in_memory(address)) w_response = 2'b11;
                    else if (error_page != 0 && (address & 32'hfffff000) == error_page)
                        w_response = 2'b10;
                    else if (m_wstrb[j]) set_memory_byte(address, m_wdata[j*8 +: 8]);
                end
                if (w_address == RX_DESCRIPTOR && m_wstrb[0]) token_write_cycle = cycle;
                if (w_address == TX_COMPLETION && m_wstrb[0]) completion_write_cycle = cycle;
                assert(m_wlast == (w_beats_left == 1))
                    else $fatal(1, "mover wlast mismatch at %h", w_address);
                w_address = w_address + MB;
                w_beats_left = w_beats_left - 1;
                if (w_beats_left == 0) begin
                    b_queue.push_back(w_response);
                    b_due.push_back(cycle + WRITE_LATENCY);
                end
            end
            if (m_bvalid && m_bready) m_bvalid <= 1'b0;
            if ((!m_bvalid || m_bready) && b_queue.size() != 0 && b_due[0] <= cycle &&
                !memory_hold && (RANDOM_STALLS == 0 || lfsr[3])) begin
                m_bvalid <= 1'b1;
                m_bresp <= b_queue.pop_front();
                void'(b_due.pop_front());
            end

            if (m_arvalid && m_arready) begin
                check_burst(m_araddr, m_arlen, m_arsize, m_arburst);
                ar_queue_address.push_back(m_araddr);
                ar_queue_beats.push_back(9'(m_arlen) + 9'd1);
                ar_due.push_back(cycle + READ_LATENCY);
            end
            if (m_rvalid && m_rready) m_rvalid <= 1'b0;
            if ((!m_rvalid || m_rready) && !memory_hold &&
                (RANDOM_STALLS == 0 || lfsr[4] || lfsr[8])) begin
                if (r_beats_left == 0 && ar_queue_address.size() != 0 && ar_due[0] <= cycle) begin
                    r_address = ar_queue_address.pop_front();
                    r_beats_left = ar_queue_beats.pop_front();
                    void'(ar_due.pop_front());
                end
                if (r_beats_left != 0) begin
                    r_response = 2'b00;
                    for (j = 0; j < MB; j = j + 1) begin
                        address = r_address + j;
                        if (!in_memory(address)) r_response = 2'b11;
                        else if (error_page != 0 && (address & 32'hfffff000) == error_page)
                            r_response = 2'b10;
                        m_rdata[j*8 +: 8] <= in_memory(address) ? memory_byte(address) : 8'hxx;
                    end
                    m_rresp <= r_response;
                    m_rlast <= r_beats_left == 1;
                    m_rvalid <= 1'b1;
                    r_address = r_address + MB;
                    r_beats_left = r_beats_left - 1;
                end
            end
            outstanding = aw_queue_address.size() + b_queue.size();
            if (outstanding > max_outstanding_writes) max_outstanding_writes = outstanding;
            if (ar_queue_address.size() > max_outstanding_reads)
                max_outstanding_reads = ar_queue_address.size();
        end
    end

    // ---------------------------------------------------------------- AXI-Lite
    task automatic wait_cycles(input integer count);
        repeat (count) @(posedge clk);
    endtask

    task automatic send_aw(input logic [15:0] address);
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
            assert(timeout < 1000) else $fatal(1, "AW timeout at %h", address);
            @(negedge clk);
            awvalid = 1'b0;
        end
    endtask

    task automatic send_w(input logic [31:0] data);
        integer timeout;
        begin
            @(negedge clk);
            wdata = data;
            wvalid = 1'b1;
            timeout = 0;
            while (!wready && timeout < 1000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 1000) else $fatal(1, "W timeout");
            @(negedge clk);
            wvalid = 1'b0;
        end
    endtask

    task automatic axil_write(input logic [15:0] address, input logic [31:0] data,
                              input logic [1:0] expected);
        integer timeout;
        begin
            send_aw(address);
            send_w(data);
            @(negedge clk);
            bready = 1'b1;
            timeout = 0;
            while (!bvalid && timeout < 100000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 100000 && bresp == expected)
                else $fatal(1, "write %h: response %0d, expected %0d", address, bresp, expected);
            @(negedge clk);
            bready = 1'b0;
        end
    endtask

    task automatic axil_read(input logic [15:0] address, output logic [31:0] data,
                             input logic [1:0] expected);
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
            assert(timeout < 1000) else $fatal(1, "AR timeout at %h", address);
            @(negedge clk);
            arvalid = 1'b0;
            wait_cycles(2);
            @(negedge clk);
            rready = 1'b1;
            timeout = 0;
            while (!rvalid && timeout < 100000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 100000 && rresp == expected)
                else $fatal(1, "read %h: response %0d, expected %0d", address, rresp, expected);
            data = rdata;
            @(negedge clk);
            rready = 1'b0;
        end
    endtask

    task automatic expect_last_command(input logic [7:0] opcode, input logic [7:0] result);
        logic [31:0] command;
        begin
            axil_read(16'h0020, command, 2'b00);
            assert(command[15:8] == opcode && command[7:0] == result)
                else $fatal(1, "command opcode %0d result %0d, expected %0d/%0d",
                            command[15:8], command[7:0], opcode, result);
        end
    endtask

    // ---------------------------------------------------------------- packets
    // d9-shaped request: 808 B in 13 beats, data only in the first beats.
    function automatic logic [7:0] request_byte(input integer seed, input integer index);
        request_byte = index < 120 || (index >= 600 && index < 616) ?
                       8'((index * 7 + seed * 13 + 1) ^ (index >> 3)) : 8'd0;
    endfunction

    // d9-shaped response: 3566 B in 56 beats, data in the first beats and a few
    // sparse words; the rest is zero.
    function automatic logic [7:0] response_byte(input integer seed, input integer index);
        response_byte = index < 200 || (index % 509 == 3) || index >= 3540 ?
                        8'((index * 5 + seed * 11 + 3) ^ (index >> 4)) : 8'd0;
    endfunction

    logic [511:0] wire_data [0:127];
    logic [63:0] wire_keep [0:127];
    logic [5:0] wire_id [0:127];
    logic wire_last [0:127];
    longint unsigned first_response_cycle;
    longint unsigned last_response_cycle;

    // A zero request with one nonzero byte at `position` (none if negative), and
    // nonzero stale bytes past the packet end in the final beat.
    integer single_position = -1;
    task automatic send_request(input integer seed, input integer bytes, input logic [5:0] id);
        integer beat;
        integer lane;
        integer timeout;
        begin
            for (beat = 0; beat * 64 < bytes; beat = beat + 1) begin
                @(negedge clk);
                for (lane = 0; lane < 64; lane = lane + 1)
                    if (seed < 0)
                        request_tdata[lane*8 +: 8] =
                            beat * 64 + lane >= bytes ? 8'hc3 :
                            (beat * 64 + lane == single_position ? 8'h01 << (lane % 8) : 8'd0);
                    else
                        request_tdata[lane*8 +: 8] = beat * 64 + lane < bytes ?
                                                     request_byte(seed, beat * 64 + lane) : 8'd0;
                request_tkeep = bytes - beat * 64 >= 64 ? ~64'd0 :
                                (64'd1 << (bytes - beat * 64)) - 64'd1;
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

    task automatic capture_response(input integer beats, input integer base);
        integer received;
        integer timeout;
        begin
            received = 0;
            timeout = 0;
            while (received < beats && timeout < 100000) begin
                @(negedge clk);
                response_tready = RANDOM_STALLS == 0 || lfsr[9] || lfsr[12];
                @(posedge clk);
                if (response_tvalid && response_tready) begin
                    if (received == 0) first_response_cycle = cycle;
                    last_response_cycle = cycle;
                    wire_data[base + received] = response_tdata;
                    wire_keep[base + received] = response_tkeep;
                    wire_id[base + received] = response_tid;
                    wire_last[base + received] = response_tlast;
                    received = received + 1;
                end
                timeout = timeout + 1;
            end
            assert(received == beats) else $fatal(1, "response capture timeout");
            @(negedge clk);
            response_tready = 1'b0;
        end
    endtask

    // The expected wire form of a response: bytes past the end are zero.
    task automatic check_response(input integer base, input integer seed, input integer bytes,
                                  input logic [5:0] id);
        integer beat;
        integer lane;
        integer beats;
        logic [511:0] expected;
        begin
            beats = (bytes + 63) / 64;
            for (beat = 0; beat < beats; beat = beat + 1) begin
                for (lane = 0; lane < 64; lane = lane + 1)
                    expected[lane*8 +: 8] = beat * 64 + lane < bytes ?
                                            response_byte(seed, beat * 64 + lane) : 8'd0;
                assert(wire_data[base + beat] == expected && wire_id[base + beat] == id &&
                       wire_last[base + beat] == (beat == beats - 1) &&
                       wire_keep[base + beat] == (bytes - beat * 64 >= 64 ? ~64'd0 :
                                                  (64'd1 << (bytes - beat * 64)) - 64'd1))
                    else $fatal(1, "response beat %0d differs (seed %0d)", beat, seed);
            end
        end
    endtask

    task automatic fill_response(input logic [31:0] address, input integer seed,
                                 input integer bytes);
        integer index;
        begin
            for (index = 0; index < bytes; index = index + 1)
                set_memory_byte(address + index, response_byte(seed, index));
            // Bytes past the end must not reach the wire.
            for (index = bytes; index < ((bytes + 63) / 64) * 64 + 64; index = index + 1)
                set_memory_byte(address + index, 8'hee);
        end
    endtask

    task automatic fill_sentinel(input logic [31:0] address, input integer bytes);
        integer index;
        for (index = 0; index < bytes; index = index + 1)
            set_memory_byte(address + index, 8'ha5);
    endtask

    // Firmware view: wait for the descriptor token in TCM.
    task automatic wait_token(output logic [31:0] token);
        integer timeout;
        begin
            timeout = 0;
            while (memory_word(RX_DESCRIPTOR) == 0 && timeout < 100000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 100000) else $fatal(1, "RX descriptor token never written");
            token = memory_word(RX_DESCRIPTOR);
        end
    endtask

    task automatic wait_completion(output logic [31:0] completion);
        integer timeout;
        begin
            timeout = 0;
            while (memory_word(TX_COMPLETION) == 0 && timeout < 100000) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            assert(timeout < 100000) else $fatal(1, "TX completion never written");
            completion = memory_word(TX_COMPLETION);
        end
    endtask

    task automatic wait_mover_idle;
        logic [31:0] status;
        integer timeout;
        begin
            timeout = 0;
            do begin
                axil_read(16'h01dc, status, 2'b00);
                timeout = timeout + 1;
            end while (status[3:1] != 3'd0 && timeout < 1000);
            assert(timeout < 1000) else $fatal(1, "mover stayed busy");
        end
    endtask

    task automatic clear_word(input logic [31:0] address);
        integer index;
        for (index = 0; index < 4; index = index + 1) set_memory_byte(address + index, 8'd0);
    endtask

    task automatic check_pushed_request(input integer seed, input integer bytes,
                                        input logic [31:0] buffer, input integer guard,
                                        input logic [5:0] id);
        integer index;
        integer beats;
        logic [31:0] info;
        begin
            for (index = 0; index < bytes; index = index + 1)
                assert(memory_byte(buffer + index) == request_byte(seed, index))
                    else $fatal(1, "pushed request byte %0d differs", index);
            for (index = bytes; index < bytes + guard; index = index + 1)
                assert(memory_byte(buffer + index) == 8'ha5)
                    else $fatal(1, "push wrote past the packet end at %0d", index);
            beats = (bytes + 63) / 64;
            info = memory_word(RX_DESCRIPTOR + 4);
            assert(info[12:0] == bytes && info[22:16] == beats && !info[30])
                else $fatal(1, "descriptor info %h", info);
            assert(memory_word(RX_DESCRIPTOR + 8) == active_generation)
                else $fatal(1, "descriptor generation");
            for (index = 0; index < beats; index = index + 1)
                assert(memory_byte(RX_DESCRIPTOR + 16 + index) ==
                       {1'b0, index == beats - 1, id})
                    else $fatal(1, "descriptor attribute %0d", index);
            assert(memory_word(RX_DESCRIPTOR + 12) ==
                   (RX_SUMMARY != 0 ? expected_summary(buffer, bytes) : 32'd0))
                else $fatal(1, "descriptor summary %h, expected %h", memory_word(RX_DESCRIPTOR + 12),
                            RX_SUMMARY != 0 ? expected_summary(buffer, bytes) : 32'd0);
        end
    endtask

    // The summary of a request as the firmware would compute it from the pushed bytes:
    // bit b set when a byte of beat b (b < 32) below the packet length is nonzero.
    function automatic logic [31:0] expected_summary(input logic [31:0] buffer,
                                                     input integer bytes);
        integer offset;
        begin
            expected_summary = '0;
            for (offset = 0; offset < bytes && offset < 32 * 64; offset = offset + 1)
                if (memory_byte(buffer + offset) != 8'd0)
                    expected_summary[offset / 64] = 1'b1;
        end
    endfunction

    // ---------------------------------------------------------------- sequence
    logic [31:0] value;
    logic [31:0] token;
    logic [31:0] completion;
    integer index;
    integer lane;
    longint unsigned start_cycle;
    longint unsigned request_cycle;

    always @(posedge clk)
        if (request_tvalid && request_tready && request_tlast) request_cycle = cycle;

    // Configuration and range checks.
    task automatic check_configuration;
        axil_write(16'h01c0, RX_BUFFER, 2'b00);
        axil_write(16'h01c4, 32'd832, 2'b00);
        axil_write(16'h01c8, 32'h8000_0000, 2'b00);
        axil_write(16'h01cc, 32'd1, 2'b00);
        expect_last_command(8'd11, 8'd16);
        axil_write(16'h01c8, RX_DESCRIPTOR + 4, 2'b00);
        axil_write(16'h01cc, 32'd1, 2'b00);
        expect_last_command(8'd11, 8'd16);
        axil_write(16'h01c8, TCM + 32'h40000 - 32'd64, 2'b00);
        axil_write(16'h01cc, 32'd1, 2'b00);
        expect_last_command(8'd11, 8'd16);
        axil_write(16'h01c8, RX_DESCRIPTOR, 2'b00);
        axil_write(16'h01d0, RX_BUFFER, 2'b00);
        axil_write(16'h01d4, TX_COMPLETION, 2'b00);
        axil_write(16'h01d8, 32'd0, 2'b00);
        expect_last_command(8'd12, 8'd5);
        axil_write(16'h01d8, 32'd4097, 2'b00);
        expect_last_command(8'd12, 8'd5);
        axil_write(16'h01d8, 32'h0040_0010, 2'b00);
        expect_last_command(8'd12, 8'd16);
        axil_write(16'h01d0, OCM + 32'h40000 - 32'd16, 2'b00);
        axil_write(16'h01d8, 32'd32, 2'b00);
        expect_last_command(8'd12, 8'd16);
        axil_write(16'h01d0, RX_BUFFER, 2'b00);
        axil_read(16'h01dc, value, 2'b00);
        assert(value[3:0] == 4'd0) else $fatal(1, "rejected commands changed the mover state");
    endtask

    // RX push of an 808 B request, armed before the packet arrives.
    task automatic check_push_armed_early;
        fill_sentinel(RX_BUFFER, 1024);
        clear_word(RX_DESCRIPTOR);
        axil_write(16'h01cc, 32'd1, 2'b00);
        expect_last_command(8'd11, 8'd0);
        axil_read(16'h01dc, value, 2'b00);
        assert(value[0]) else $fatal(1, "mover not armed");
        axil_write(16'h0114, 32'd1, 2'b00);
        expect_last_command(8'd3, 8'd11);
        send_request(1, REQUEST_BYTES, 6'd5);
        wait_token(token);
        $display("rx push 808 B: %0d cycles from the last request beat to the token write",
                 token_write_cycle - request_cycle);
        check_pushed_request(1, REQUEST_BYTES, RX_BUFFER, 24, 6'd5);
        wait_mover_idle();
        axil_read(16'h0100, value, 2'b00);
        assert(value[0]) else $fatal(1, "pushed request was not popped");
        axil_read(16'h01dc, value, 2'b00);
        assert(value[3:0] == 4'd0 && value[23:16] == 8'd0) else $fatal(1, "mover status %h", value);
        assert(idle) else $fatal(1, "provider not idle after the push");
    endtask

    // The summary against single nonzero bytes: every beat of an 808 B request, at its
    // first, middle and last byte and at the last packet byte, plus the all-zero
    // request. Bytes past the packet end are nonzero on the wire and must not count.
    task automatic check_summary_positions;
        integer beat;
        integer which;
        integer position;
        logic [31:0] summary;
        begin
            for (beat = -1; beat < (REQUEST_BYTES + 63) / 64; beat = beat + 1) begin
                for (which = 0; which < (beat < 0 ? 1 : 4); which = which + 1) begin
                    position = beat < 0 ? -1 :
                               which == 0 ? beat * 64 :
                               which == 1 ? beat * 64 + 29 :
                               which == 2 ? beat * 64 + 63 : REQUEST_BYTES - 1;
                    if (position >= REQUEST_BYTES) position = REQUEST_BYTES - 1;
                    single_position = position;
                    fill_sentinel(RX_BUFFER, 1024);
                    clear_word(RX_DESCRIPTOR);
                    axil_write(16'h01cc, 32'd1, 2'b00);
                    send_request(-1, REQUEST_BYTES, 6'd7);
                    wait_token(token);
                    summary = memory_word(RX_DESCRIPTOR + 12);
                    assert(summary == (RX_SUMMARY == 0 || position < 0 ? 32'd0 :
                                       32'd1 << (position / 64)))
                        else $fatal(1, "summary %h for a nonzero byte at %0d", summary, position);
                    for (index = 0; index < REQUEST_BYTES; index = index + 1)
                        assert(memory_byte(RX_BUFFER + index) ==
                               (index == position ? 8'h01 << (index % 64 % 8) : 8'd0))
                            else $fatal(1, "pushed byte %0d of the single-byte request", index);
                    wait_mover_idle();
                end
            end
            single_position = -1;
            $display("summary: %0d single-byte requests and the zero request",
                     4 * ((REQUEST_BYTES + 63) / 64));
        end
    endtask

    // The same request through the register path reads the same words.
    task automatic check_push_matches_register_path;
        send_request(1, REQUEST_BYTES, 6'd5);
        wait_cycles(4);
        axil_read(16'h0104, value, 2'b00);
        assert(value == token + 1) else $fatal(1, "register-path token");
        for (index = 0; index < REQUEST_BYTES; index = index + 4) begin
            axil_read(16'h1000 + index, value, 2'b00);
            for (lane = 0; lane < 4 && index + lane < REQUEST_BYTES; lane = lane + 1)
                assert(value[lane*8 +: 8] == memory_byte(RX_BUFFER + index + lane))
                    else $fatal(1, "register path and push differ at byte %0d", index + lane);
        end
        axil_write(16'h0114, token + 1, 2'b00);
        expect_last_command(8'd3, 8'd0);
    endtask

    // Armed after arrival: the push starts at the arm.
    task automatic check_push_armed_late;
        fill_sentinel(RX_BUFFER, 1024);
        clear_word(RX_DESCRIPTOR);
        send_request(2, REQUEST_BYTES, 6'd6);
        wait_cycles(20);
        assert(memory_word(RX_DESCRIPTOR) == 0) else $fatal(1, "push without an arm");
        axil_write(16'h01cc, 32'd1, 2'b00);
        wait_token(token);
        check_pushed_request(2, REQUEST_BYTES, RX_BUFFER, 24, 6'd6);
    endtask

    // TX pull of a 3566 B sparse response, against the same response staged
    // through the registers.
    task automatic check_pull_matches_register_path;
        fill_response(RX_BUFFER, 3, RESPONSE_BYTES);
        clear_word(TX_COMPLETION);
        axil_read(16'h0144, token, 2'b00);
        start_cycle = cycle;
        axil_write(16'h01d8, {16'd21, 16'(RESPONSE_BYTES)}, 2'b00);
        expect_last_command(8'd12, 8'd0);
        capture_response(56, 0);
        wait_completion(completion);
        $display("tx pull 3566 B: %0d cycles from the doorbell to the first beat, %0d to the completion write",
                 first_response_cycle - start_cycle, completion_write_cycle - start_cycle);
        assert(completion == (32'h8000_0000 | (32'(token[15:0]) << 8)))
            else $fatal(1, "completion %h for token %0d", completion, token);
        check_response(0, 3, RESPONSE_BYTES, 6'd21);
        axil_read(16'h0144, value, 2'b00);
        assert(value == token + 1) else $fatal(1, "pull did not advance the stage token");
        for (index = 0; index < 56; index = index + 1) begin
            for (lane = 0; lane < 16; lane = lane + 1) begin
                value = 0;
                for (integer b = 0; b < 4; b = b + 1)
                    if (index * 64 + lane * 4 + b < RESPONSE_BYTES)
                        value[b*8 +: 8] = response_byte(3, index * 64 + lane * 4 + b);
                axil_write(16'h3000 + index * 64 + lane * 4, value, 2'b00);
            end
            axil_write(16'h4000 + index * 8, wire_keep[index][31:0], 2'b00);
            axil_write(16'h4004 + index * 8, wire_keep[index][63:32], 2'b00);
            axil_write(16'h4200 + index * 4, {25'd0, index == 55, 6'd21}, 2'b00);
        end
        axil_write(16'h0148, 32'd56, 2'b00);
        axil_write(16'h014c, token + 1, 2'b00);
        expect_last_command(8'd4, 8'd0);
        capture_response(56, 64);
        for (index = 0; index < 56; index = index + 1)
            assert(wire_data[index] == wire_data[64 + index] &&
                   wire_keep[index] == wire_keep[64 + index] &&
                   wire_id[index] == wire_id[64 + index] &&
                   wire_last[index] == wire_last[64 + index])
                else $fatal(1, "pulled and staged responses differ at beat %0d", index);
    endtask

    // Short pull: only the first data beats are read, the rest of the packet leaves as
    // zero beats, also over transmit slots that still hold an earlier nonzero packet.
    task automatic check_short_pull;
        integer slot;
        integer beat;
        logic [511:0] expected;
        if (SHORT_PULL == 0) begin
            axil_write(16'h01d8, {8'd3, 8'd21, 16'(RESPONSE_BYTES)}, 2'b00);
            expect_last_command(8'd12, 8'd16);
        end else begin
            axil_write(16'h01d8, {8'd57, 8'd21, 16'(RESPONSE_BYTES)}, 2'b00);
            expect_last_command(8'd12, 8'd5);
            // Every slot first holds a dense nonzero packet.
            for (index = 0; index < RESPONSE_BYTES + 64; index = index + 1)
                set_memory_byte(RX_BUFFER + index, 8'((index * 3) | 1));
            for (slot = 0; slot < 4; slot = slot + 1) begin
                clear_word(TX_COMPLETION);
                axil_write(16'h01d8, {16'd21, 16'(RESPONSE_BYTES)}, 2'b00);
                expect_last_command(8'd12, 8'd0);
                capture_response(56, 0);
                wait_completion(completion);
            end
            // 150 data bytes, zero to the end of the third beat, garbage past it.
            for (index = 0; index < RESPONSE_BYTES + 64; index = index + 1)
                set_memory_byte(RX_BUFFER + index, index < 150 ? response_byte(5, index) :
                                                   (index < 192 ? 8'h00 : 8'hee));
            for (slot = 0; slot < 4; slot = slot + 1) begin
                clear_word(TX_COMPLETION);
                start_cycle = cycle;
                axil_write(16'h01d8, {8'd3, 8'd21, 16'(RESPONSE_BYTES)}, 2'b00);
                expect_last_command(8'd12, 8'd0);
                capture_response(56, 0);
                wait_completion(completion);
                if (slot == 0)
                    $display("tx short pull 3566 B (3 data beats): %0d cycles from the doorbell to the first beat, %0d to the completion write",
                             first_response_cycle - start_cycle, completion_write_cycle - start_cycle);
                for (beat = 0; beat < 56; beat = beat + 1) begin
                    for (lane = 0; lane < 64; lane = lane + 1)
                        expected[lane*8 +: 8] = beat * 64 + lane < 150 ?
                                                response_byte(5, beat * 64 + lane) : 8'd0;
                    assert(wire_data[beat] == expected && wire_id[beat] == 6'd21 &&
                           wire_last[beat] == (beat == 55) &&
                           wire_keep[beat] == (beat == 55 ? (64'd1 << 46) - 64'd1 : ~64'd0))
                        else $fatal(1, "short pull: slot %0d beat %0d differs", slot, beat);
                end
            end
            // All beats as data is a full pull.
            axil_write(16'h01d8, {8'd56, 8'd21, 16'(RESPONSE_BYTES)}, 2'b00);
            expect_last_command(8'd12, 8'd0);
            capture_response(56, 0);
            wait_completion(completion);
            assert(wire_data[3][7:0] == 8'hee) else $fatal(1, "a 56-beat pull did not read beat 3");
        end
    endtask

    // Short and odd lengths.
    task automatic check_pull_lengths;
        for (index = 0; index < 4; index = index + 1) begin
            integer bytes;
            bytes = index == 0 ? 1 : (index == 1 ? 64 : (index == 2 ? 65 : 92));
            fill_response(OCM + 32'h100, 10 + index, bytes);
            clear_word(TX_COMPLETION);
            axil_write(16'h01d0, OCM + 32'h100, 2'b00);
            axil_write(16'h01d8, {16'd7, 16'(bytes)}, 2'b00);
            expect_last_command(8'd12, 8'd0);
            capture_response((bytes + 63) / 64, 0);
            wait_completion(completion);
            check_response(0, 10 + index, bytes, 6'd7);
        end
        axil_write(16'h01d0, RX_BUFFER, 2'b00);
    endtask

    // A pull rung before an arm reads the buffer before the push overwrites it,
    // and stage writes are refused while the pull owns the transmit side.
    task automatic check_pull_before_push;
        // Four committed responses fill the transmit queue, so the next pull waits
        // for a slot while the arm and the request are already there.
        wait_mover_idle();
        axil_write(16'h01d0, OCM + 32'h100, 2'b00);
        for (index = 0; index < 4; index = index + 1) begin
            fill_response(OCM + 32'h100, 40 + index, 64);
            clear_word(TX_COMPLETION);
            axil_write(16'h01d8, {16'd7, 16'd64}, 2'b00);
            wait_completion(completion);
            wait_mover_idle();
        end
        axil_write(16'h01d0, RX_BUFFER, 2'b00);
        fill_response(RX_BUFFER, 4, RESPONSE_BYTES);
        clear_word(TX_COMPLETION);
        clear_word(RX_DESCRIPTOR);
        send_request(5, REQUEST_BYTES, 6'd8);
        axil_write(16'h01d8, {16'd21, 16'(RESPONSE_BYTES)}, 2'b00);
        expect_last_command(8'd12, 8'd0);
        axil_write(16'h01cc, 32'd1, 2'b00);
        expect_last_command(8'd11, 8'd0);
        axil_write(16'h01d8, {16'd21, 16'(RESPONSE_BYTES)}, 2'b00);
        expect_last_command(8'd12, 8'd11);
        axil_write(16'h3000, 32'd1, 2'b00);
        expect_last_command(8'd10, 8'd11);
        wait_cycles(300);
        assert(memory_word(RX_DESCRIPTOR) == 0) else $fatal(1, "push overtook a pending pull");
        for (index = 0; index < 4; index = index + 1) begin
            capture_response(1, 0);
            check_response(0, 40 + index, 64, 6'd7);
        end
        capture_response(56, 0);
        wait_completion(completion);
        wait_token(token);
        check_response(0, 4, RESPONSE_BYTES, 6'd21);
        check_pushed_request(5, REQUEST_BYTES, RX_BUFFER, 0, 6'd8);
        assert(completion_write_cycle < token_write_cycle) else $fatal(1, "push overtook the pull");
    endtask

    // A request larger than the capacity is described, not copied or popped.
    task automatic check_oversize_request;
        axil_write(16'h01c4, 32'd256, 2'b00);
        fill_sentinel(RX_BUFFER, 1024);
        clear_word(RX_DESCRIPTOR);
        send_request(6, REQUEST_BYTES, 6'd9);
        axil_write(16'h01cc, 32'd1, 2'b00);
        wait_token(token);
        value = memory_word(RX_DESCRIPTOR + 4);
        assert(value[30] && value[12:0] == REQUEST_BYTES) else $fatal(1, "oversize descriptor %h", value);
        assert(memory_byte(RX_BUFFER) == 8'ha5) else $fatal(1, "oversize request was copied");
        wait_mover_idle();
        axil_read(16'h0100, value, 2'b00);
        assert(!value[0]) else $fatal(1, "oversize request was popped");
        axil_write(16'h0114, token, 2'b00);
        expect_last_command(8'd3, 8'd0);
        axil_write(16'h01c4, 32'd832, 2'b00);
    endtask

    // A bus error is reported and nothing is published.
    task automatic check_bus_errors;
        error_page = RX_BUFFER & 32'hfffff000;
        clear_word(RX_DESCRIPTOR);
        send_request(7, REQUEST_BYTES, 6'd5);
        axil_write(16'h01cc, 32'd1, 2'b00);
        wait_cycles(800);
        assert(memory_word(RX_DESCRIPTOR) == 0) else $fatal(1, "token after a bus error");
        // The failed push used up the arm.
        axil_read(16'h01dc, value, 2'b00);
        assert(value[3:0] == 4'd0 && value[23:16] == 8'd14) else $fatal(1, "bus error status %h", value);
        axil_read(16'h0100, value, 2'b00);
        assert(!value[0]) else $fatal(1, "failed push popped the request");
        fill_response(RX_BUFFER + 32'h2000, 8, 128);
        axil_write(16'h01d0, RX_BUFFER + 32'h2000, 2'b00);
        error_page = (RX_BUFFER + 32'h2000) & 32'hfffff000;
        clear_word(TX_COMPLETION);
        axil_write(16'h01d8, {16'd7, 16'd128}, 2'b00);
        wait_completion(completion);
        assert(completion[7:0] == 8'd14) else $fatal(1, "pull error completion %h", completion);
        axil_read(16'h0140, value, 2'b00);
        assert(value[15:9] == 7'd0) else $fatal(1, "failed pull committed");
        error_page = 32'h0;
        axil_write(16'h01d0, RX_BUFFER, 2'b00);
    endtask

    // A rebind during a push cancels it: no token, and the arm is gone.
    task automatic check_rebind_cancels_push;
        wait_mover_idle();
        clear_word(RX_DESCRIPTOR);
        axil_write(16'h01cc, 32'd1, 2'b00);
        memory_hold = 1'b1;
        wait_cycles(50);
        axil_read(16'h01dc, value, 2'b00);
        assert(value[1]) else $fatal(1, "push did not start");
        active_generation = 32'd10;
        request_generation = 32'd10;
        wait_cycles(3);
        memory_hold = 1'b0;
        wait_cycles(800);
        assert(memory_word(RX_DESCRIPTOR) == 0) else $fatal(1, "token after a rebind");
        axil_read(16'h01dc, value, 2'b00);
        assert(value[3:0] == 4'd0 && value[23:16] == 8'd12) else $fatal(1, "rebind status %h", value);
        axil_write(16'h001c, 32'd10, 2'b00);
    endtask

    // Back-to-back request/response loop over one buffer, as the firmware runs it.
    task automatic check_request_response_loop;
        for (index = 0; index < 4; index = index + 1) begin
            clear_word(RX_DESCRIPTOR);
            axil_write(16'h01cc, 32'd1, 2'b00);
            send_request(20 + index, REQUEST_BYTES, 6'd5);
            wait_token(token);
            check_pushed_request(20 + index, REQUEST_BYTES, RX_BUFFER, 0, 6'd5);
            fill_response(RX_BUFFER, 30 + index, RESPONSE_BYTES);
            clear_word(TX_COMPLETION);
            axil_write(16'h01d8, {16'd21, 16'(RESPONSE_BYTES)}, 2'b00);
            capture_response(56, 0);
            wait_completion(completion);
            check_response(0, 30 + index, RESPONSE_BYTES, 6'd21);
        end
    endtask

    initial begin
        resetn = 1'b0;
        selected = 1'b0;
        quiesce = 1'b0;
        abort_provider = 1'b0;
        active_generation = 32'd0;
        awvalid = 1'b0;
        wvalid = 1'b0;
        bready = 1'b0;
        arvalid = 1'b0;
        rready = 1'b0;
        request_tvalid = 1'b0;
        request_tdata = '0;
        request_tkeep = '0;
        request_tid = '0;
        request_tlast = 1'b0;
        request_generation = 32'd0;
        response_tready = 1'b0;
        for (index = 0; index < 262144; index = index + 1) begin
            tcm[index] = 8'h00;
            ocm[index] = 8'h00;
        end
        wait_cycles(5);
        resetn = 1'b1;
        wait_cycles(3);

        axil_read(16'h0158, value, 2'b00);
        assert(value == ((RX_SUMMARY != 0 ? 32'h8000_000f : 32'h8000_0007) |
                         (SHORT_PULL != 0 ? 32'h20 : 32'h0)))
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

        check_configuration();
        check_push_armed_early();
        check_push_matches_register_path();
        check_summary_positions();
        check_push_armed_late();
        check_pull_matches_register_path();
        check_pull_lengths();
        check_short_pull();
        check_pull_before_push();
        check_oversize_request();
        check_bus_errors();
        check_rebind_cancels_push();
        check_request_response_loop();
        wait_cycles(10);
        assert(idle) else $fatal(1, "provider not idle at the end");
        $display("outstanding: writes %0d, reads %0d", max_outstanding_writes, max_outstanding_reads);
        $display("r5_provider_mover_tb: PASS");
        $finish;
    end

    initial begin
        #20ms;
        $fatal(1, "r5_provider_mover_tb: timeout");
    end
endmodule
