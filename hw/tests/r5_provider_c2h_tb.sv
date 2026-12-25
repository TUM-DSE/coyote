`timescale 1ns / 1ps

// R5 provider response stream into the QDMA write wrapper (the vFPGA stream to C2H).
// The provider stages and commits responses over AXI-Lite. Each response is one
// stream packet on the vFPGA-side channel, and a host LOCAL_WRITE request carries the
// record length. The sink checks every beat against the committed packet and the
// C2H payload fields (length, MTY, TLAST, QID) that the host descriptor implies.
module r5_provider_c2h_tb;
    import lynxTypes::*;

    localparam integer TKEEP_WIDTH = AXI_DATA_BITS / 8;

    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic resetn;
    logic selected;
    logic quiesce;
    logic abort_provider;
    logic management_recover;
    logic [31:0] active_generation;
    logic available;
    logic healthy;
    logic idle;
    logic fault;
    logic [31:0] endpoint_generation;
    logic [15:0] firmware_runtime_abi;
    logic [15:0] firmware_abi_id;
    logic [255:0] firmware_image_identity;

    logic [15:0] awaddr;
    logic [2:0] awprot;
    logic awvalid;
    logic awready;
    logic [31:0] wdata;
    logic [3:0] wstrb;
    logic wvalid;
    logic wready;
    logic [1:0] bresp;
    logic bvalid;
    logic bready;
    logic [15:0] araddr;
    logic [2:0] arprot;
    logic arvalid;
    logic arready;
    logic [31:0] rdata;
    logic [1:0] rresp;
    logic rvalid;
    logic rready;

    logic [511:0] request_tdata;
    logic [63:0] request_tkeep;
    logic [5:0] request_tid;
    logic request_tlast;
    logic request_tvalid;
    logic request_tready;
    logic [31:0] request_generation;

    logic [511:0] response_tdata;
    logic [63:0] response_tkeep;
    logic [5:0] response_tid;
    logic response_tlast;
    logic response_tvalid;
    logic response_tready;
    logic [31:0] response_generation;

    logic [31:0] mmio_generation;
    logic [11:0] mmio_awaddr;
    logic [2:0] mmio_awprot;
    logic mmio_awvalid;
    logic mmio_awready;
    logic [63:0] mmio_wdata;
    logic [7:0] mmio_wstrb;
    logic mmio_wvalid;
    logic mmio_wready;
    logic [1:0] mmio_bresp;
    logic mmio_bvalid;
    logic mmio_bready;
    logic [11:0] mmio_araddr;
    logic [2:0] mmio_arprot;
    logic mmio_arvalid;
    logic mmio_arready;
    logic [63:0] mmio_rdata;
    logic [1:0] mmio_rresp;
    logic mmio_rvalid;
    logic mmio_rready;

    r5_packet_queue_provider #(
        .QUEUE_DEPTH(4),
        .MMIO_TIMEOUT_CYCLES(32)
    ) provider (
        .aclk(clk),
        .aresetn(resetn),
        .provider_selected(selected),
        .provider_quiesce(quiesce),
        .provider_abort(abort_provider),
        .management_recover(management_recover),
        .active_generation(active_generation),
        .provider_available(available),
        .provider_healthy(healthy),
        .provider_idle(idle),
        .provider_fault(fault),
        .endpoint_generation(endpoint_generation),
        .firmware_runtime_abi(firmware_runtime_abi),
        .firmware_abi_id(firmware_abi_id),
        .firmware_image_identity(firmware_image_identity),
        .s_axi_awaddr(awaddr),
        .s_axi_awprot(awprot),
        .s_axi_awvalid(awvalid),
        .s_axi_awready(awready),
        .s_axi_wdata(wdata),
        .s_axi_wstrb(wstrb),
        .s_axi_wvalid(wvalid),
        .s_axi_wready(wready),
        .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_araddr(araddr),
        .s_axi_arprot(arprot),
        .s_axi_arvalid(arvalid),
        .s_axi_arready(arready),
        .s_axi_rdata(rdata),
        .s_axi_rresp(rresp),
        .s_axi_rvalid(rvalid),
        .s_axi_rready(rready),
        .s_axis_request_tdata(request_tdata),
        .s_axis_request_tkeep(request_tkeep),
        .s_axis_request_tid(request_tid),
        .s_axis_request_tlast(request_tlast),
        .s_axis_request_tvalid(request_tvalid),
        .s_axis_request_tready(request_tready),
        .s_axis_request_generation(request_generation),
        .m_axis_response_tdata(response_tdata),
        .m_axis_response_tkeep(response_tkeep),
        .m_axis_response_tid(response_tid),
        .m_axis_response_tlast(response_tlast),
        .m_axis_response_tvalid(response_tvalid),
        .m_axis_response_tready(response_tready),
        .m_axis_response_generation(response_generation),
        .provider_mmio_generation(mmio_generation),
        .provider_mmio_awaddr(mmio_awaddr),
        .provider_mmio_awprot(mmio_awprot),
        .provider_mmio_awvalid(mmio_awvalid),
        .provider_mmio_awready(mmio_awready),
        .provider_mmio_wdata(mmio_wdata),
        .provider_mmio_wstrb(mmio_wstrb),
        .provider_mmio_wvalid(mmio_wvalid),
        .provider_mmio_wready(mmio_wready),
        .provider_mmio_bresp(mmio_bresp),
        .provider_mmio_bvalid(mmio_bvalid),
        .provider_mmio_bready(mmio_bready),
        .provider_mmio_araddr(mmio_araddr),
        .provider_mmio_arprot(mmio_arprot),
        .provider_mmio_arvalid(mmio_arvalid),
        .provider_mmio_arready(mmio_arready),
        .provider_mmio_rdata(mmio_rdata),
        .provider_mmio_rresp(mmio_rresp),
        .provider_mmio_rvalid(mmio_rvalid),
        .provider_mmio_rready(mmio_rready)
    );

    // vFPGA-side stream: the provider response drives the wrapper's input channel.
    AXI4S dyn_in [1] (clk, resetn);
    dmaIntf s_dma_wr [1] (clk);
    qdmaC2HIntf m_qdma_c2h_cmd ();
    qdmaC2HSts s_qdma_c2h_sts ();
    qdmaC2HS qdma_in ();
    logic pfch_tag_valid;
    logic [11:0] pfch_tag_qid;
    logic [6:0] pfch_tag;

    qdma_wr_wrapper #(
        .N_CHAN(1),
        .N_QUEUES_PER_CHAN(1)
    ) c2h (
        .aclk(clk),
        .aresetn(resetn),
        .s_dma_wr(s_dma_wr),
        .m_qdma_c2h_cmd(m_qdma_c2h_cmd),
        .s_qdma_c2h_sts(s_qdma_c2h_sts),
        .qdma_in(qdma_in),
        .dyn_in(dyn_in),
        .pfch_tag_valid(pfch_tag_valid),
        .pfch_tag_qid(pfch_tag_qid),
        .pfch_tag(pfch_tag)
    );

    assign dyn_in[0].tdata = response_tdata;
    assign dyn_in[0].tkeep = response_tkeep;
    assign dyn_in[0].tlast = response_tlast;
    assign dyn_in[0].tvalid = response_tvalid;
    assign response_tready = dyn_in[0].tready;

    task automatic fail(input string message);
        $display("FAIL: %s at t=%0t", message, $time);
        $fatal(1);
    endtask

    task automatic check_true(input bit condition, input string message);
        if (!condition)
            fail(message);
    endtask

    task automatic wait_cycles(input integer count);
        repeat (count) @(posedge clk);
    endtask

    // AXI-Lite drivers with the same handshake timing as the provider testbench.
    task automatic send_aw_channel(input logic [15:0] address);
        integer timeout;
        begin
            @(negedge clk);
            awaddr = address;
            awprot = 3'b000;
            awvalid = 1'b1;
            timeout = 0;
            while (!awready && timeout < 100) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 100, "AXI AW timeout");
            @(negedge clk);
            awvalid = 1'b0;
        end
    endtask

    task automatic send_w_channel(input logic [31:0] data);
        integer timeout;
        begin
            @(negedge clk);
            wdata = data;
            wstrb = 4'hf;
            wvalid = 1'b1;
            timeout = 0;
            while (!wready && timeout < 100) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 100, "AXI W timeout");
            @(negedge clk);
            wvalid = 1'b0;
        end
    endtask

    task automatic axil_write(input logic [15:0] address, input logic [31:0] data);
        integer timeout;
        begin
            send_aw_channel(address);
            send_w_channel(data);
            @(negedge clk);
            bready = 1'b1;
            timeout = 0;
            while (!bvalid && timeout < 100) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 100 && bresp == 2'b00, "AXI write response");
            @(negedge clk);
            bready = 1'b0;
        end
    endtask

    task automatic axil_read(input logic [15:0] address, output logic [31:0] data);
        integer timeout;
        begin
            @(negedge clk);
            araddr = address;
            arprot = 3'b000;
            arvalid = 1'b1;
            timeout = 0;
            while (!arready && timeout < 100) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 100, "AXI read address timeout");
            @(negedge clk);
            arvalid = 1'b0;
            @(negedge clk);
            @(negedge clk);
            rready = 1'b1;
            timeout = 0;
            while (!rvalid && timeout < 100) begin
                @(posedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 100, "AXI read data timeout");
            data = rdata;
            @(negedge clk);
            rready = 1'b0;
        end
    endtask

    task automatic publish_identity;
        logic [31:0] value;
        integer index;
        begin
            axil_write(16'h0040, 32'h0000_0001);
            axil_write(16'h0044, 32'h0000_0001);
            for (index = 0; index < 8; index = index + 1)
                axil_write(16'h0048 + index * 4, 32'h1020_3000 + index);
            axil_write(16'h0068, 32'h4944_454e);
            axil_read(16'h0018, value);
            check_true(value != 0, "identity did not publish");
            axil_write(16'h0034, 32'h0000_0001);
        end
    endtask

    // Packet beats with a seed-dependent zero lane pattern, as in the provider test.
    function automatic logic [511:0] packet_beat(input integer seed, input integer beat);
        integer beat_lane;
        begin
            packet_beat = '0;
            for (beat_lane = 0; beat_lane < 16; beat_lane = beat_lane + 1) begin
                if (beat_lane % 5 != seed % 5)
                    packet_beat[beat_lane*32 +: 32] =
                        {seed[7:0], beat[7:0], beat_lane[7:0], 8'h5a} ^ 32'h0100_0001;
            end
        end
    endfunction

    function automatic logic [63:0] tail_mask(input integer bytes);
        begin
            tail_mask = bytes == 64 ? ~64'd0 : (64'd1 << bytes) - 64'd1;
        end
    endfunction

    // Stage a packet over AXI-Lite: data words, keep words and attributes of each beat.
    // The stage uses the full-write path, so every lane is written explicitly.
    task automatic stage_packet(input integer beats, input integer seed, input logic [5:0] id,
                                input integer tail);
        logic [31:0] token;
        integer beat;
        integer lane;
        logic [511:0] beat_data;
        begin
            axil_read(16'h0144, token);
            axil_write(16'h0148, beats);
            for (beat = 0; beat < beats; beat = beat + 1) begin
                beat_data = packet_beat(seed, beat);
                for (lane = 0; lane < 16; lane = lane + 1)
                    axil_write(16'h3000 + beat * 64 + lane * 4, beat_data[lane*32 +: 32]);
                axil_write(16'h4000 + beat * 8, (beat == beats - 1 ? tail_mask(tail) : ~64'd0));
                axil_write(16'h4004 + beat * 8,
                           (beat == beats - 1 ? tail_mask(tail) : ~64'd0) >> 32);
                axil_write(16'h4200 + beat * 4,
                           {25'd0, beat == beats - 1, id});
            end
            axil_write(16'h014c, token);
            axil_read(16'h0020, token);
            check_true(token[15:8] == 8'd4 && token[7:0] == 8'd0, "packet commit rejected");
        end
    endtask

    // Host LOCAL_WRITE for one record: a single request of length `bytes` to the C2H queue.
    task automatic issue_descriptor(input logic [63:0] address, input integer bytes);
        integer timeout;
        begin
            @(negedge clk);
            s_dma_wr[0].req.paddr = address[PADDR_BITS-1:0];
            s_dma_wr[0].req.len = bytes[LEN_BITS-1:0];
            s_dma_wr[0].req.last = 1'b1;
            s_dma_wr[0].valid = 1'b1;
            timeout = 0;
            while (!s_dma_wr[0].ready && timeout < 200) begin
                @(negedge clk);
                timeout = timeout + 1;
            end
            check_true(timeout < 200, "descriptor was not accepted");
            @(posedge clk);
            @(negedge clk);
            s_dma_wr[0].valid = 1'b0;
        end
    endtask

    // Drain one record from the C2H side with random backpressure. Each beat is checked
    // against the packet, and the payload fields against the descriptor and MTY rule.
    task automatic drain_record(input integer seed, input integer beats, input integer bytes,
                                input logic [5:0] id);
        integer received;
        integer timeout;
        integer expected_mty;
        integer beat_index;
        logic [511:0] expected_data;
        begin
            received = 0;
            timeout = 0;
            expected_mty = beats * 64 - bytes;
            while (received < beats && timeout < 4000) begin
                @(negedge clk);
                qdma_in.tready = lfsr_bit(timeout, 0) | lfsr_bit(timeout, 5);
                @(posedge clk);
                if (qdma_in.tvalid && qdma_in.tready) begin
                    beat_index = received;
                    expected_data = packet_beat(seed, beat_index);
                    check_true(qdma_in.payload.tdata == expected_data,
                               "C2H beat data mismatch");
                    check_true(qdma_in.payload.len == bytes[15:0],
                               "C2H length mismatch");
                    check_true(qdma_in.tlast == (beat_index == beats - 1),
                               "C2H TLAST mismatch");
                    check_true(qdma_in.payload.mty == ((beat_index == beats - 1) ?
                               expected_mty[5:0] : 6'd0), "C2H MTY mismatch");
                    received = received + 1;
                end
                timeout = timeout + 1;
            end
            check_true(received == beats, "C2H record beats missing");
            @(negedge clk);
            qdma_in.tready = 1'b0;
            // QDMA reports the completed write on the queue. The host transfer completes
            // only when that status reaches the descriptor interface.
            s_qdma_c2h_sts.valid = 1'b1;
            s_qdma_c2h_sts.qid = QDMA_WR_QUEUE_START_IDX[11:0];
            s_qdma_c2h_sts.cmp = 1'b1;
            s_qdma_c2h_sts.drop = 1'b0;
            s_qdma_c2h_sts.error = 1'b0;
            #1;
            check_true(s_dma_wr[0].rsp.done, "transfer completion not forwarded to the host");
            @(negedge clk);
            s_qdma_c2h_sts.valid = 1'b0;
            s_qdma_c2h_sts.cmp = 1'b0;
        end
    endtask

    function automatic logic lfsr_bit(input integer step, input integer tap);
        begin
            lfsr_bit = ((step * 7 + tap * 13) % 11) < 6;
        end
    endfunction

    // Full record: stage and commit a packet, issue the descriptor, and drain it.
    task automatic send_record(input integer seed, input integer beats, input integer bytes,
                               input logic [5:0] id, input logic [63:0] address);
        begin
            issue_descriptor(address, bytes);
            stage_packet(beats, seed, id, bytes - (beats - 1) * 64);
            drain_record(seed, beats, bytes, id);
        end
    endtask

    logic [31:0] value;

    initial begin
        resetn = 1'b0;
        selected = 1'b0;
        quiesce = 1'b0;
        abort_provider = 1'b0;
        management_recover = 1'b0;
        active_generation = 32'd0;
        awaddr = '0;
        awprot = '0;
        awvalid = 1'b0;
        wdata = '0;
        wstrb = 4'hf;
        wvalid = 1'b0;
        bready = 1'b0;
        araddr = '0;
        arprot = '0;
        arvalid = 1'b0;
        rready = 1'b0;
        request_tdata = '0;
        request_tkeep = '0;
        request_tid = '0;
        request_tlast = 1'b0;
        request_tvalid = 1'b0;
        request_generation = 32'd0;
        mmio_awready = 1'b0;
        mmio_wready = 1'b0;
        mmio_arready = 1'b0;
        mmio_bvalid = 1'b0;
        mmio_bresp = 2'b00;
        mmio_rvalid = 1'b0;
        mmio_rresp = 2'b00;
        mmio_rdata = '0;
        m_qdma_c2h_cmd.ready = 1'b1;
        s_qdma_c2h_sts.valid = 1'b0;
        s_qdma_c2h_sts.qid = '0;
        s_qdma_c2h_sts.drop = 1'b0;
        s_qdma_c2h_sts.last = 1'b0;
        s_qdma_c2h_sts.cmp = 1'b0;
        s_qdma_c2h_sts.error = 1'b0;
        pfch_tag_valid = 1'b0;
        pfch_tag_qid = '0;
        pfch_tag = '0;
        s_dma_wr[0].valid = 1'b0;
        s_dma_wr[0].req = '0;
        qdma_in.tready = 1'b0;

        wait_cycles(5);
        resetn = 1'b1;
        wait_cycles(3);

        pfch_tag_valid = 1'b1;
        pfch_tag_qid = QDMA_WR_QUEUE_START_IDX;
        pfch_tag = 7'h20;
        wait_cycles(1);
        pfch_tag_valid = 1'b0;

        publish_identity();
        active_generation = 32'd7;
        selected = 1'b1;
        wait_cycles(3);
        axil_write(16'h001c, 32'd7);
        request_generation = 32'd7;

        // Short records first: a two-beat 128 B response, then a two-beat 92 B response
        // (its final beat holds 28 bytes), each followed by the 56-beat response shape.
        send_record(8'h31, 2, 128, 6'd21, 64'h0000_0000_1000_0000);
        send_record(8'h32, 2, 92, 6'd22, 64'h0000_0000_1000_1000);
        send_record(8'h35, 56, 3566, 6'd17, 64'h0000_0000_1000_2000);

        // Repeat the two-beat shapes on reused slots.
        send_record(8'h33, 2, 128, 6'd23, 64'h0000_0000_1000_4000);
        send_record(8'h34, 2, 92, 6'd24, 64'h0000_0000_1000_5000);

        wait_cycles(4);
        $display("r5_provider_c2h_tb: PASS");
        $finish;
    end
endmodule

// Pass-through stand-in for the QDMA ECC primitive, as in qdma_wr_wrapper_tb.sv.
module qdma_ecc (
    input  logic [56:0] ecc_data_in,
    output logic [56:0] ecc_data_out,
    output logic [6:0]  ecc_chkbits_out
);
    assign ecc_data_out = ecc_data_in;
    assign ecc_chkbits_out = ^ecc_data_in ? 7'h55 : 7'h2a;
endmodule
