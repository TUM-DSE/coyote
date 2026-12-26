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

// Request route into the R5 provider. A 512-bit AXI4 write leg (the shell's route) feeds
// r5_request_window_axi, the window and the packet queue, while DMA requests use the
// request stream. The two share the queue input packet by packet: a window packet holds
// the DMA stream, and a window doorbell waits for an open DMA packet to end. The mover
// pushes each packet into R5 TCM, where it must match the bytes sent.
module r5_request_route_tb #(
    parameter integer SHORT_PULL = 0
);
    localparam logic [31:0] TCM = 32'hffe0_0000;
    localparam logic [31:0] RX_BUFFER = 32'hffe2_1000;
    localparam logic [31:0] RX_DESCRIPTOR = 32'hffe2_0f00;
    localparam logic [31:0] DOORBELL = 32'h0000_0400;
    localparam logic [31:0] TX_BUFFER = 32'hffe2_8000;
    localparam logic [31:0] TX_COMPLETION = 32'hffe2_0f80;
    localparam integer D9_BYTES = 808;
    localparam integer D3_BYTES = 112;
    localparam logic [1:0] RESP_OKAY = 2'b00;

    logic clk = 1'b0;
    always #2 clk = ~clk;

    logic resetn;
    logic selected;
    logic [31:0] active_generation;
    logic available, healthy, idle, fault;
    logic [31:0] endpoint_generation;
    logic [15:0] firmware_runtime_abi, firmware_abi_id;
    logic [255:0] firmware_image_identity;

    // Provider control (AXI4-Lite).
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

    // Host write leg (AXI4, 512-bit), as the shell carries it.
    logic [5:0]   s_axi_awid;
    logic [31:0]  s_axi_awaddr;
    logic [7:0]   s_axi_awlen;
    logic [2:0]   s_axi_awsize;
    logic         s_axi_awvalid;
    logic         s_axi_awready;
    logic [511:0] s_axi_wdata;
    logic [63:0]  s_axi_wstrb;
    logic         s_axi_wvalid;
    logic         s_axi_wready;
    logic [5:0]   s_axi_bid;
    logic [1:0]   s_axi_bresp;
    logic         s_axi_bvalid;
    logic         s_axi_bready;

    // Window port between the adapter and the packet queue.
    logic [31:0]  win_awaddr;
    logic         win_awvalid, win_awready;
    logic [511:0] win_wdata;
    logic [63:0]  win_wstrb;
    logic         win_wvalid, win_wready;
    logic [1:0]   win_bresp;
    logic         win_bvalid, win_bready;

    // DMA request stream.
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
    logic [127:0] m_wdata, m_rdata;
    logic [15:0] m_wstrb;
    logic m_wlast, m_wvalid, m_wready;
    logic [1:0] m_bresp, m_rresp;
    logic m_bvalid, m_bready, m_rlast, m_rvalid, m_rready;

    logic [5:0]   s_axi_arid;
    logic [7:0]   s_axi_arlen;
    logic         s_axi_arvalid, s_axi_arready;
    logic [5:0]   s_axi_rid;
    logic [511:0] s_axi_rdata;
    logic [1:0]   s_axi_rresp;
    logic         s_axi_rlast, s_axi_rvalid, s_axi_rready;

    r5_request_window_axi #(
        .ID_BITS(6)
    ) inst_leg (
        .aclk(clk), .aresetn(resetn),
        .s_axi_awid(s_axi_awid), .s_axi_awaddr(s_axi_awaddr), .s_axi_awlen(s_axi_awlen),
        .s_axi_awsize(s_axi_awsize), .s_axi_awvalid(s_axi_awvalid), .s_axi_awready(s_axi_awready),
        .s_axi_wdata(s_axi_wdata), .s_axi_wstrb(s_axi_wstrb),
        .s_axi_wvalid(s_axi_wvalid), .s_axi_wready(s_axi_wready),
        .s_axi_bid(s_axi_bid), .s_axi_bresp(s_axi_bresp),
        .s_axi_bvalid(s_axi_bvalid), .s_axi_bready(s_axi_bready),
        .s_axi_arid(s_axi_arid), .s_axi_arlen(s_axi_arlen), .s_axi_arvalid(s_axi_arvalid),
        .s_axi_arready(s_axi_arready), .s_axi_rid(s_axi_rid), .s_axi_rdata(s_axi_rdata),
        .s_axi_rresp(s_axi_rresp), .s_axi_rlast(s_axi_rlast), .s_axi_rvalid(s_axi_rvalid),
        .s_axi_rready(s_axi_rready),
        .win_awaddr(win_awaddr), .win_awvalid(win_awvalid), .win_awready(win_awready),
        .win_wdata(win_wdata), .win_wstrb(win_wstrb),
        .win_wvalid(win_wvalid), .win_wready(win_wready),
        .win_bresp(win_bresp), .win_bvalid(win_bvalid), .win_bready(win_bready)
    );

    r5_packet_queue_provider #(
        .QUEUE_DEPTH(4),
        .MMIO_TIMEOUT_CYCLES(32),
        .MOVER_ENABLE(1),
        .MOVER_DATA_BITS(128),
        .MOVER_SHORT_PULL(SHORT_PULL),
        .REQUEST_WINDOW(1),
        .REQUEST_WINDOW_HOST_BITS(512)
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
        .request_window_awaddr(win_awaddr), .request_window_awvalid(win_awvalid),
        .request_window_awready(win_awready), .request_window_wdata(win_wdata),
        .request_window_wstrb(win_wstrb), .request_window_wvalid(win_wvalid),
        .request_window_wready(win_wready), .request_window_bresp(win_bresp),
        .request_window_bvalid(win_bvalid), .request_window_bready(win_bready)
    );

    // A DMA beat is never taken while a window packet streams.
    always @(posedge clk) begin
        if (resetn && request_tvalid && request_tready && dut.win_sel)
            $fatal(1, "DMA beat accepted during a window packet");
    end

    // ---------------------------------------------------------------- TCM model
    // Single-outstanding AXI4 slave over the R5 TCM window (256 KB).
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

    // ---------------------------------------------------------------- provider helpers
    integer index;
    logic [31:0] value;

    task automatic wait_cycles(input integer count);
        repeat (count) @(posedge clk);
    endtask

    task automatic axil_write(input logic [15:0] address, input logic [31:0] data);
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
            assert(bvalid && bresp == 2'b00) else $fatal(1, "write %h: response %0d", address, bresp);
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

    task automatic arm_push;
        axil_write(16'h01cc, 32'd1);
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

    function automatic logic [7:0] pkt_byte(input integer seed, input integer index);
        pkt_byte = 8'((index * 7) + (seed * 13) + 1) ^ 8'(index >> 3);
    endfunction

    // Descriptor length of the landed packet.
    function automatic integer landed_bytes;
        landed_bytes = integer'({tcm[RX_DESCRIPTOR-TCM+7], tcm[RX_DESCRIPTOR-TCM+6],
                                 tcm[RX_DESCRIPTOR-TCM+5], tcm[RX_DESCRIPTOR-TCM+4]} & 32'h1fff);
    endfunction

    task automatic check_landed(input integer seed, input integer bytes);
        integer k;
        begin
            for (k = 0; k < bytes; k = k + 1)
                assert(tcm[RX_BUFFER-TCM+k] == pkt_byte(seed, k))
                    else $fatal(1, "pushed byte %0d: %h, expected %h (seed %0d, %0d B)",
                                k, tcm[RX_BUFFER-TCM+k], pkt_byte(seed, k), seed, bytes);
            assert(landed_bytes() == bytes) else $fatal(1, "descriptor length %0d, expected %0d",
                                                       landed_bytes(), bytes);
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

    // ---------------------------------------------------------------- DMA stream
    // Sends beats [first, first+count) of a `bytes`-long packet on the request stream.
    // tlast is set on the packet's final beat only, so a partial send leaves it open.
    task automatic send_dma_beats(input integer seed, input integer bytes, input logic [5:0] id,
                                  input integer first, input integer count);
        integer beat, lane, timeout;
        begin
            for (beat = first; beat < first + count && beat * 64 < bytes; beat = beat + 1) begin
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
            request_tlast = 1'b0;
        end
    endtask

    // ---------------------------------------------------------------- window leg
    // Burst data for the next write burst, one 512-bit word per beat.
    logic [511:0] wbuf [0:15];

    // Window packet of `bytes` bytes: beats are the packet bytes, junk past the end.
    task automatic fill_window(input integer seed, input integer bytes);
        integer b, j;
        begin
            for (b = 0; b < 16; b++) begin
                wbuf[b] = '0;
                for (j = 0; j < 64; j++) begin
                    if (b * 64 + j < bytes) wbuf[b][j*8 +: 8] = pkt_byte(seed, b * 64 + j);
                    else wbuf[b][j*8 +: 8] = 8'hEE;
                end
            end
        end
    endtask

    // A read burst on the leg answers DECERR on every beat, with rlast on the last.
    task automatic read_check(input integer beats);
        integer k, timeout;
        begin
            @(negedge clk);
            s_axi_arid = 6'd4;
            s_axi_arlen = 8'(beats - 1);
            s_axi_arvalid = 1'b1;
            timeout = 0;
            do begin
                @(posedge clk);
                timeout = timeout + 1;
            end while (!s_axi_arready && timeout < 1000);
            @(negedge clk);
            s_axi_arvalid = 1'b0;
            for (k = 0; k < beats; k++) begin
                timeout = 0;
                while (!s_axi_rvalid && timeout < 1000) begin
                    @(negedge clk);
                    timeout = timeout + 1;
                end
                assert (s_axi_rvalid && s_axi_rresp == 2'b11 && s_axi_rid == 6'd4) else
                    $fatal(1, "read beat %0d: rvalid %0b resp %0d", k, s_axi_rvalid, s_axi_rresp);
                assert (s_axi_rlast == (k == beats - 1)) else $fatal(1, "read beat %0d: rlast", k);
                @(negedge clk);
            end
        end
    endtask

    // Bytes per write beat of the window bursts, log2: 6 for full 64 B beats, 4 for a
    // 64 B line split into 16 B beats (as the PCIe path delivers a write-combining line).
    integer narrow_size = 6;

    // One AXI4 write burst of `beats` beats of 2**size bytes from wbuf, starting at
    // `address` (wbuf[first] holds the 64 B line at `address`), with random W gaps.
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
                    assert (timeout < 2000) else $fatal(1, "W beat %0d at %h stalled", k, address);
                end while (!s_axi_wready);
            end
            @(negedge clk);
            s_axi_wvalid = 1'b0;

            timeout = 0;
            do begin
                @(posedge clk);
                timeout = timeout + 1;
                assert (timeout < 2000) else $fatal(1, "B for %h missing", address);
            end while (!s_axi_bvalid);
            assert (s_axi_bid == id) else $fatal(1, "B id %0d, expected %0d", s_axi_bid, id);
            assert (s_axi_bresp == expected) else
                $fatal(1, "burst at %h: response %0d, expected %0d", address, s_axi_bresp, expected);
            @(negedge clk);
        end
    endtask

    task automatic write_burst(input logic [5:0] id, input logic [31:0] address,
                               input integer beats, input integer first, input logic [1:0] expected);
        write_burst_sized(id, address, beats, first, 6, expected);
    endtask

    // A window packet: its beats as one burst (or, with narrow_size < 6, each 64 B line
    // as one burst of narrow beats, last line first), then the doorbell (stream ID `id`).
    task automatic send_window_packet(input integer seed, input integer bytes, input logic [5:0] id);
        integer beats, line;
        begin
            beats = (bytes + 63) / 64;
            fill_window(seed, bytes);
            if (narrow_size == 6) begin
                write_burst(6'd1, 32'h0000_0000, beats, 0, RESP_OKAY);
            end else begin
                line = beats - 1;
                while (line >= 0) begin
                    write_burst_sized(6'd1, 32'(line * 64), 64 >> narrow_size, line, narrow_size, RESP_OKAY);
                    line = line - 1;
                end
            end
            wbuf[0] = '0;
            wbuf[0][12:0] = 13'(bytes);
            wbuf[0][21:16] = id;
            write_burst(6'd3, DOORBELL, 1, 0, RESP_OKAY);
        end
    endtask

    // ---------------------------------------------------------------- short pull
    // Response beats, and DMA beats accepted while a pull is open.
    logic [511:0] wire_data [0:15];
    logic [63:0] wire_keep [0:15];
    logic [5:0] wire_id [0:15];
    logic wire_last [0:15];
    logic pull_open = 1'b0;
    integer dma_in_pull = 0;

    always @(posedge clk) begin
        if (resetn && pull_open && request_tvalid && request_tready) dma_in_pull <= dma_in_pull + 1;
    end

    task automatic capture_response(input integer beats);
        integer received, timeout;
        begin
            received = 0;
            timeout = 0;
            while (received < beats && timeout < 20000) begin
                @(posedge clk);
                if (response_tvalid && response_tready) begin
                    wire_data[received] = response_tdata;
                    wire_keep[received] = response_tkeep;
                    wire_id[received] = response_tid;
                    wire_last[received] = response_tlast;
                    received = received + 1;
                end
                timeout = timeout + 1;
            end
            assert(received == beats) else $fatal(1, "response capture: %0d of %0d beats", received, beats);
        end
    endtask

    function automatic logic [31:0] tcm_word(input logic [31:0] address);
        tcm_word = {tcm[address-TCM+3], tcm[address-TCM+2], tcm[address-TCM+1], tcm[address-TCM]};
    endfunction

    // The window request is answered by the R5 from its own bytes (xor 3c for the first
    // 150 bytes). The pull sends 3 of 13 beats; the rest of the response is zero on the
    // wire even though TCM holds junk there. A 112 B DMA request is accepted during the pull.
    task automatic check_window_short_pull;
        integer b, lane, i, dma_start, dma_during;
        logic [31:0] pull_token;
        logic [31:0] completion;
        logic [511:0] expected;
        begin
            clear_token();
            fill_sentinel(D9_BYTES);
            arm_push();
            send_window_packet(31, D9_BYTES, 6'd9);
            wait_token(token);
            check_landed(31, D9_BYTES);
            check_sentinel(D9_BYTES);

            for (i = 0; i < 192; i++)
                tcm[TX_BUFFER-TCM+i] = i < 150 ? pkt_byte(31, i) ^ 8'h3c : 8'h00;
            for (i = 192; i < D9_BYTES + 64; i++) tcm[TX_BUFFER-TCM+i] = 8'hee;
            for (i = 0; i < 4; i++) tcm[TX_COMPLETION-TCM+i] = 8'd0;
            axil_write(16'h01d0, TX_BUFFER);
            axil_write(16'h01d4, TX_COMPLETION);
            axil_read(16'h0144, pull_token);

            dma_start = dma_in_pull;
            pull_open = 1'b1;
            fork
                begin
                    axil_write(16'h01d8, {8'd3, 8'd21, 16'(D9_BYTES)});
                    capture_response(13);
                end
                begin
                    wait_cycles(4);
                    send_dma_beats(12, D3_BYTES, 6'd6, 0, 2);
                end
            join
            pull_open = 1'b0;
            dma_during = dma_in_pull - dma_start;
            index = 0;
            while (tcm_word(TX_COMPLETION) == 0 && index < 2000) begin
                @(posedge clk);
                index = index + 1;
            end
            completion = tcm_word(TX_COMPLETION);
            assert(completion == (32'h8000_0000 | (32'(pull_token[15:0]) << 8)))
                else $fatal(1, "short pull completion %h", completion);

            for (b = 0; b < 13; b++) begin
                for (lane = 0; lane < 64; lane++)
                    expected[lane*8 +: 8] = b < 3 ? tcm[TX_BUFFER-TCM+b*64+lane] : 8'd0;
                assert(wire_data[b] == expected && wire_id[b] == 6'd21 && wire_last[b] == (b == 12) &&
                       wire_keep[b] == (b == 12 ? (64'd1 << 40) - 64'd1 : ~64'd0))
                    else $fatal(1, "window short pull: beat %0d differs", b);
            end
            assert(dma_during > 0) else $fatal(1, "no DMA beat was accepted during the pull");

            // The DMA request that arrived during the pull lands byte-exact.
            clear_token();
            fill_sentinel(D3_BYTES);
            arm_push();
            wait_token(token);
            check_landed(12, D3_BYTES);
            check_sentinel(D3_BYTES);
            $display("window request answered via short pull (3 of 13 beats), %0d DMA beats accepted during the pull: byte-exact",
                     dma_during);
        end
    endtask

    // ---------------------------------------------------------------- tests
    logic [31:0] token;
    logic window_done;
    logic dma_done;
    event window_go;
    event dma_go;
    integer win_seed;
    integer win_bytes;
    logic [5:0] win_id;

    // Workers send traffic concurrently with the consumer.
    initial begin : window_worker
        forever begin
            @(window_go);
            send_window_packet(win_seed, win_bytes, win_id);
            window_done = 1'b1;
        end
    end

    initial begin : dma_worker
        forever begin
            @(dma_go);
            send_dma_beats(5, D3_BYTES, 6'd5, 0, 2);
            send_dma_beats(6, D3_BYTES, 6'd6, 0, 2);
            send_dma_beats(7, D3_BYTES, 6'd7, 0, 2);
            dma_done = 1'b1;
        end
    end
    integer seen [0:3];
    integer k, found;

    // Consumer: one armed push per packet; each landed packet must match one of the
    // seeds in `seeds`, and each seed is seen once.
    task automatic consume_packets(input integer count, input integer seed_base);
        integer n, s, m, len;
        logic match;
        begin
            for (n = 0; n < count; n++) begin
                clear_token();
                arm_push();
                wait_token(token);
                len = landed_bytes();
                found = -1;
                for (s = 0; s < 4; s++) begin
                    match = 1'b1;
                    for (m = 0; m < len; m++)
                        if (tcm[RX_BUFFER-TCM+m] != pkt_byte(seed_base + s, m)) match = 1'b0;
                    if (match && found < 0) found = s;
                end
                assert(found >= 0) else $fatal(1, "landed packet of %0d B matches no sent packet", len);
                seen[found] = seen[found] + 1;
            end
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
        s_axi_awid = '0;
        s_axi_awaddr = '0;
        s_axi_awlen = '0;
        s_axi_awsize = 3'd6;
        s_axi_awvalid = 1'b0;
        s_axi_wdata = '0;
        s_axi_wstrb = '0;
        s_axi_wvalid = 1'b0;
        s_axi_bready = 1'b1;
        s_axi_arvalid = 1'b0;
        s_axi_rready = 1'b1;
        request_tvalid = 1'b0;
        request_tdata = '0;
        request_tkeep = '0;
        request_tid = '0;
        request_tlast = 1'b0;
        response_tready = 1'b1;
        for (index = 0; index < 262144; index = index + 1) tcm[index] = 8'h00;
        wait_cycles(5);
        resetn = 1'b1;
        wait_cycles(3);

        axil_read(16'h0158, value);
        assert(value == (32'h8000_0017 | (SHORT_PULL != 0 ? 32'h20 : 32'h0)))
            else $fatal(1, "feature word %h", value);
        axil_write(16'h0040, 32'd1);
        axil_write(16'h0044, 32'd1);
        for (index = 0; index < 8; index = index + 1)
            axil_write(16'h0048 + index * 4, 32'h5000_0000 + index);
        axil_write(16'h0068, 32'h4944_454e);
        axil_write(16'h0034, 32'd1);
        active_generation = 32'd9;
        request_generation = 32'd9;
        selected = 1'b1;
        wait_cycles(3);
        axil_write(16'h001c, 32'd9);
        axil_write(16'h01c0, RX_BUFFER);
        axil_write(16'h01c4, 32'd832);
        axil_write(16'h01c8, RX_DESCRIPTOR);
        axil_write(16'h01d0, RX_BUFFER);

        // 808 B window packet through the AXI leg, window idle. The leg answers
        //    a read with DECERR on every beat, so a host read does not hang.
        read_check(2);
        clear_token();
        fill_sentinel(D9_BYTES);
        arm_push();
        send_window_packet(1, D9_BYTES, 6'd9);
        wait_token(token);
        check_landed(1, D9_BYTES);
        check_sentinel(D9_BYTES);
        $display("AXI leg: 808 B window packet landed byte-exact");

        // 112 B DMA packet with the window idle.
        clear_token();
        fill_sentinel(D3_BYTES);
        arm_push();
        send_dma_beats(2, D3_BYTES, 6'd3, 0, 2);
        wait_token(token);
        check_landed(2, D3_BYTES);
        check_sentinel(D3_BYTES);
        $display("DMA stream: 112 B packet landed byte-exact with the window idle");

        // Two DMA packets back to back, with no idle cycle between them, then a
        //     window packet straight after the second. Each packet's slot is committed
        //     before the next packet writes.
        for (k = 0; k < 4; k++) seen[k] = 0;
        window_done = 1'b0;
        win_seed = 11;
        win_bytes = D3_BYTES;
        win_id = 6'd2;
        send_dma_beats(9, D3_BYTES, 6'd9, 0, 2);
        send_dma_beats(10, D3_BYTES, 6'd10, 0, 2);
        -> window_go;
        consume_packets(3, 9);
        index = 0;
        while (!window_done && index < 2000) begin
            @(negedge clk);
            index = index + 1;
        end
        assert(window_done) else $fatal(1, "window packet after back-to-back DMA packets stalled");
        for (k = 0; k < 3; k++)
            assert(seen[k] == 1) else $fatal(1, "packet %0d landed %0d times", k, seen[k]);
        $display("back-to-back DMA packets with no idle cycle, then a window packet: all byte-exact");

        // A DMA packet is left open after its first beat. The window doorbell must wait
        //    for the packet to end; the packets then land in that order.
        clear_token();
        arm_push();
        send_dma_beats(3, 128, 6'd4, 0, 1);
        window_done = 1'b0;
        win_seed = 4;
        win_bytes = D3_BYTES;
        win_id = 6'd3;
        -> window_go;
        wait_cycles(60);
        assert(!window_done) else $fatal(1, "window doorbell passed an open DMA packet");
        send_dma_beats(3, 128, 6'd4, 1, 1);
        index = 0;
        while (!window_done && index < 2000) begin
            @(negedge clk);
            index = index + 1;
        end
        assert(window_done) else $fatal(1, "window doorbell never accepted");
        wait_token(token);
        check_landed(3, 128);
        clear_token();
        arm_push();
        wait_token(token);
        check_landed(4, D3_BYTES);
        $display("window doorbell waited for the open DMA packet; both packets landed in order");

        // Window and DMA traffic at the same time: three DMA packets and one window
        //    packet, with the mover pushing them while they arrive.
        for (k = 0; k < 4; k++) seen[k] = 0;
        window_done = 1'b0;
        dma_done = 1'b0;
        win_seed = 8;
        win_bytes = D9_BYTES;
        win_id = 6'd8;
        -> window_go;
        -> dma_go;
        consume_packets(4, 5);
        index = 0;
        while (!(window_done && dma_done) && index < 2000) begin
            @(negedge clk);
            index = index + 1;
        end
        assert(window_done && dma_done) else $fatal(1, "senders did not finish");
        for (k = 0; k < 4; k++)
            assert(seen[k] == 1) else $fatal(1, "packet %0d landed %0d times", k, seen[k]);
        $display("DMA and window packets interleaved: each landed once, byte-exact");

        if (SHORT_PULL != 0) check_window_short_pull;

        // The same 808 B packet with each 64 B line as four 16 B beats, lines last first,
        //    then interleaved with DMA packets in the same form.
        narrow_size = 4;
        clear_token();
        fill_sentinel(D9_BYTES);
        arm_push();
        send_window_packet(12, D9_BYTES, 6'd9);
        wait_token(token);
        check_landed(12, D9_BYTES);
        check_sentinel(D9_BYTES);
        for (k = 0; k < 4; k++) seen[k] = 0;
        window_done = 1'b0;
        dma_done = 1'b0;
        win_seed = 8;
        win_bytes = D9_BYTES;
        win_id = 6'd8;
        -> window_go;
        -> dma_go;
        consume_packets(4, 5);
        index = 0;
        while (!(window_done && dma_done) && index < 4000) begin
            @(negedge clk);
            index = index + 1;
        end
        assert(window_done && dma_done) else $fatal(1, "narrow senders did not finish");
        for (k = 0; k < 4; k++)
            assert(seen[k] == 1) else $fatal(1, "narrow: packet %0d landed %0d times", k, seen[k]);
        narrow_size = 6;
        $display("AXI leg: 808 B as 16 B beats, alone and interleaved with DMA: byte-exact");


        wait_cycles(10);
        assert(idle) else $fatal(1, "provider not idle at the end");
        $display("r5_request_route_tb: PASS");
        $finish;
    end

    initial begin
        #20ms;
        $fatal(1, "r5_request_route_tb: timeout");
    end
endmodule
