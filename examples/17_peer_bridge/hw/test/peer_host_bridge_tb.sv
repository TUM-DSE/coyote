`timescale 1ns / 1ps

import lynxTypes::*;
import coyote_peer_pkg::*;

// Host bridge against a far end that echoes every frame: host packets must
// come back unchanged, and the transmit/receive logs must hold one ordered
// timestamp per frame, readable through the control registers. The host feeds
// its packets with gaps; the bridge must hold each one until its last beat,
// then send it without gaps, and drop (and count) a packet that is too long.
module tb;
    logic aclk = 1'b0, init_clk = 1'b0, uclk_a = 1'b0, uclk_b = 1'b0;
    always #2.0 aclk = !aclk;
    always #5.0 init_clk = !init_clk;
    always #1.2412 uclk_a = !uclk_a;
    always #1.2413 uclk_b = !uclk_b;
    logic aresetn = 1'b0, sys_reset = 1'b1;

    logic a_pma, a_rpb, b_pma, b_rpb;
    logic [255:0] a_tx_d, a_rx_d, b_tx_d, b_rx_d;
    logic [31:0]  a_tx_k, a_rx_k, b_tx_k, b_rx_k;
    logic a_tx_l, a_tx_v, a_tx_r, a_rx_l, a_rx_v, b_tx_l, b_tx_v, b_tx_r, b_rx_l, b_rx_v;
    logic [15:0] a_nfc_d, b_nfc_d;
    logic a_nfc_v, a_nfc_r, b_nfc_v, b_nfc_r;
    logic a_ch, b_ch, a_he, b_he, a_se, b_se, a_cv, a_cp, b_cv, b_cp;

    peer_aurora_link_model #(.WIRE_NS(60.0), .LINK_UP_NS(300.0), .CRC_LATENCY(2)) inst_link (
        .a_user_clk(uclk_a), .a_pma_init(a_pma), .a_reset_pb(a_rpb),
        .a_tx_tdata(a_tx_d), .a_tx_tkeep(a_tx_k), .a_tx_tlast(a_tx_l), .a_tx_tvalid(a_tx_v), .a_tx_tready(a_tx_r),
        .a_rx_tdata(a_rx_d), .a_rx_tkeep(a_rx_k), .a_rx_tlast(a_rx_l), .a_rx_tvalid(a_rx_v),
        .a_nfc_tdata(a_nfc_d), .a_nfc_tvalid(a_nfc_v), .a_nfc_tready(a_nfc_r),
        .a_channel_up(a_ch), .a_hard_err(a_he), .a_soft_err(a_se), .a_crc_valid(a_cv), .a_crc_pass(a_cp),
        .b_user_clk(uclk_b), .b_pma_init(b_pma), .b_reset_pb(b_rpb),
        .b_tx_tdata(b_tx_d), .b_tx_tkeep(b_tx_k), .b_tx_tlast(b_tx_l), .b_tx_tvalid(b_tx_v), .b_tx_tready(b_tx_r),
        .b_rx_tdata(b_rx_d), .b_rx_tkeep(b_rx_k), .b_rx_tlast(b_rx_l), .b_rx_tvalid(b_rx_v),
        .b_nfc_tdata(b_nfc_d), .b_nfc_tvalid(b_nfc_v), .b_nfc_tready(b_nfc_r),
        .b_channel_up(b_ch), .b_hard_err(b_he), .b_soft_err(b_se), .b_crc_valid(b_cv), .b_crc_pass(b_cp),
        .cable_cut(1'b0), .corrupt_a_to_b(1'b0), .corrupt_b_to_a(1'b0), .hard_err_a(1'b0), .soft_err_b(1'b0));

    logic [511:0] a_s_d, a_m_d, b_d;
    logic [63:0] a_s_k, a_m_k, b_k;
    logic a_s_l, a_s_v, a_s_r, a_m_l, a_m_v, a_m_r, b_l, b_v, b_r;
    peer_link_status_t [0:0] st_a;
    peer_link_status_t st_b;
    peer_link_control_t [0:0] ctl_a;

    `define TRANSPORT(side, s_d, s_k, s_l, s_v, s_r, m_d, m_k, m_l, m_v, m_r, st_s, ctl_s) \
    peer_aurora_transport #(.RX_FIFO_DEPTH(128), .RX_PAUSE_THRESHOLD(64), .TX_FIFO_DEPTH(64), \
        .COMMIT_DEPTH(128), .MAX_FRAME_BEATS(80), .INIT_PMA_CYCLES(20), .INIT_RESET_CYCLES(40), \
        .RETRAIN_HOLD_CYCLES(64), .OPERATIONAL_DELAY(64), .VERDICT_DELAY(5)) inst_``side ( \
        .init_clk(init_clk), .sys_reset(sys_reset), .core_pma_init(side``_pma), .core_reset_pb(side``_rpb), \
        .core_phy_ready(1'b1), .user_clk(uclk_``side), \
        .core_tx_tdata(side``_tx_d), .core_tx_tkeep(side``_tx_k), .core_tx_tlast(side``_tx_l), \
        .core_tx_tvalid(side``_tx_v), .core_tx_tready(side``_tx_r), \
        .core_rx_tdata(side``_rx_d), .core_rx_tkeep(side``_rx_k), .core_rx_tlast(side``_rx_l), .core_rx_tvalid(side``_rx_v), \
        .core_nfc_tdata(side``_nfc_d), .core_nfc_tvalid(side``_nfc_v), .core_nfc_tready(side``_nfc_r), \
        .core_channel_up(side``_ch), .core_lane_up({4{side``_ch}}), .core_hard_err(side``_he), .core_soft_err(side``_se), \
        .core_crc_valid(side``_cv), .core_crc_pass(side``_cp), .aclk(aclk), .aresetn(aresetn), \
        .s_send_tdata(s_d), .s_send_tkeep(s_k), .s_send_tlast(s_l), .s_send_tvalid(s_v), .s_send_tready(s_r), \
        .m_recv_tdata(m_d), .m_recv_tkeep(m_k), .m_recv_tlast(m_l), .m_recv_tvalid(m_v), .m_recv_tready(m_r), \
        .status(st_s), .control(ctl_s));

    `TRANSPORT(a, a_s_d, a_s_k, a_s_l, a_s_v, a_s_r, a_m_d, a_m_k, a_m_l, a_m_v, a_m_r, st_a[0], ctl_a[0])
    // Far end echoes every received frame.
    `TRANSPORT(b, b_d, b_k, b_l, b_v, b_r, b_d, b_k, b_l, b_v, b_r, st_b, '0)

    AXI4L control(aclk, aresetn);
    AXI4S host_in[1](aclk, aresetn);
    AXI4S app_in[1](aclk, aresetn);
    AXI4S app_out[1](aclk, aresetn);
    AXI4S host_out[1](aclk, aresetn);
    AXI4S peer_recv[1](aclk, aresetn);
    AXI4S peer_send[1](aclk, aresetn);

    localparam int TX_MAX = 24;
    peer_host_bridge #(.LOG_DEPTH(64), .TX_HOLD_DEPTH(32), .TX_MAX_FRAME_BEATS(TX_MAX)) dut (
        .s_axi_ctrl(control), .s_axis_host_in(host_in), .m_axis_host_in(app_in),
        .s_axis_host_out(app_out), .m_axis_host_out(host_out),
        .s_axis_peer_recv(peer_recv), .m_axis_peer_send(peer_send),
        .peer_status(st_a), .peer_control(ctl_a), .aclk(aclk), .aresetn(aresetn));

    assign peer_recv[0].tdata = a_m_d; assign peer_recv[0].tkeep = a_m_k;
    assign peer_recv[0].tlast = a_m_l; assign peer_recv[0].tvalid = a_m_v;
    assign a_m_r = peer_recv[0].tready;
    assign a_s_d = peer_send[0].tdata; assign a_s_k = peer_send[0].tkeep;
    assign a_s_l = peer_send[0].tlast; assign a_s_v = peer_send[0].tvalid;
    assign peer_send[0].tready = a_s_r;
    assign app_out[0].tvalid = 1'b0; assign app_out[0].tdata = '0; assign app_out[0].tkeep = '0;
    assign app_out[0].tlast = 1'b0; assign app_in[0].tready = 1'b1;
    assign host_out[0].tready = 1'b1;

    int errors = 0;
    task automatic read64(input logic [11:0] address, output logic [63:0] data);
        @(negedge aclk);
        control.araddr = address; control.arvalid = 1'b1;
        while (!control.arready) @(negedge aclk);
        @(posedge aclk); @(negedge aclk);
        control.arvalid = 1'b0; control.rready = 1'b1;
        while (!control.rvalid) @(negedge aclk);
        data = control.rdata;
        if (control.rresp != 2'b00) begin
            $display("ERROR read %h answered %b", address, control.rresp); errors++;
        end
        @(posedge aclk); @(negedge aclk);
        control.rready = 1'b0;
    endtask
    task automatic write64(input logic [11:0] address, input logic [63:0] data,
                           input logic [7:0] strb = 8'hff);
        logic aw_done, w_done;
        @(negedge aclk);
        control.awaddr = address; control.awvalid = 1'b1;
        control.wdata = data; control.wstrb = strb; control.wvalid = 1'b1;
        aw_done = 1'b0; w_done = 1'b0;
        while (!(aw_done && w_done)) begin
            @(posedge aclk);
            if (control.awvalid && control.awready) aw_done = 1'b1;
            if (control.wvalid && control.wready) w_done = 1'b1;
            @(negedge aclk);
            if (aw_done) control.awvalid = 1'b0;
            if (w_done) control.wvalid = 1'b0;
        end
        control.bready = 1'b1;
        while (!control.bvalid) @(negedge aclk);
        if (control.bresp != 2'b00) begin
            $display("ERROR write %h answered %b", address, control.bresp); errors++;
        end
        @(posedge aclk); @(negedge aclk);
        control.bready = 1'b0;
    endtask

    // Frames 0..FRAMES-1 and FRAMES+1 have k+1 beats; frame FRAMES is one
    // beat longer than the bridge holds and must not reach the link.
    localparam int FRAMES = 20;
    localparam int OVERSIZE = FRAMES;
    localparam int TOTAL = FRAMES + 2;
    localparam int SENT = TOTAL - 1;
    function automatic int beats_of(input int k);
        return k == OVERSIZE ? TX_MAX + 1 : k + 1;
    endfunction
    int received = 0;
    // Byte i of beat j of frame k; the final beat carries (k % 64) + 1 bytes.
    function automatic logic [7:0] pattern(input int k, input int j, input int i);
        return 8'(k * 16 + j * 3 + i);
    endfunction
    function automatic logic keep_of(input int k, input int j, input int i);
        return j != beats_of(k) - 1 || i <= k % 64;
    endfunction
    int send_frame = 0, send_beat = 0;
    // The host offers a beat on about two cycles of three, and keeps an
    // offered beat until it is taken.
    logic host_offer = 1'b0;
    int unsigned pace = 32'h1234_5678;
    always @(posedge aclk) begin
        pace <= pace * 1103515245 + 12345;
        if (!host_offer || host_in[0].tready) host_offer <= pace[17:16] != 2'd0;
    end
    always_comb begin
        host_in[0].tvalid = host_offer && send_frame < TOTAL && aresetn && st_a[0].link_up;
        host_in[0].tlast = send_beat == beats_of(send_frame) - 1;
        for (int i = 0; i < 64; i++) begin
            host_in[0].tdata[8*i +: 8] = pattern(send_frame, send_beat, i);
            host_in[0].tkeep[i] = keep_of(send_frame, send_beat, i);
        end
    end
    logic [63:0] host_last [TOTAL];
    always @(posedge aclk) begin
        if (host_in[0].tvalid && host_in[0].tready) begin
            if (host_in[0].tlast) begin
                host_last[send_frame] <= dut.now;
                send_frame <= send_frame + 1; send_beat <= 0;
            end
            else send_beat <= send_beat + 1;
        end
    end
    // Once a frame has started on the link, it has a beat on every cycle.
    logic send_open = 1'b0;
    int send_gaps = 0;
    always @(posedge aclk) begin
        if (send_open && !peer_send[0].tvalid) send_gaps++;
        if (peer_send[0].tvalid && peer_send[0].tready) send_open <= !peer_send[0].tlast;
    end
    int recv_frame = 0, recv_beat = 0;
    always @(posedge aclk) begin
        if (host_out[0].tvalid && host_out[0].tready) begin
            for (int i = 0; i < 64; i++) begin
                logic want_keep;
                want_keep = keep_of(recv_frame, recv_beat, i);
                if (host_out[0].tkeep[i] != want_keep ||
                    (want_keep && host_out[0].tdata[8*i +: 8] != pattern(recv_frame, recv_beat, i))) begin
                    $display("ERROR frame %0d beat %0d byte %0d", recv_frame, recv_beat, i);
                    errors++;
                    break;
                end
            end
            if (host_out[0].tlast != (recv_beat == beats_of(recv_frame) - 1)) begin
                $display("ERROR frame %0d ends at beat %0d", recv_frame, recv_beat); errors++;
            end
            if (host_out[0].tlast) begin
                received++; recv_beat = 0;
                recv_frame = recv_frame + 1 == OVERSIZE ? OVERSIZE + 1 : recv_frame + 1;
            end
            else recv_beat++;
        end
    end

    logic [63:0] value, tx_cycle, rx_first, rx_last, prev_tx;
    initial begin
        control.araddr = '0; control.arvalid = 0; control.awaddr = '0; control.awvalid = 0;
        control.wvalid = 0; control.bready = 0; control.rready = 0; control.wdata = '0; control.wstrb = '0;
        control.arprot = '0; control.awprot = '0; control.arqos = '0; control.awqos = '0;
        control.arregion = '0; control.awregion = '0;
        repeat (20) @(posedge init_clk);
        sys_reset = 1'b0;
        aresetn = 1'b1;
        read64(12'h000, value);
        if (value[63:32] != 32'h50425247 || value[31:16] != 2 || value[15:0] != 64) begin
            $display("ERROR identity %h", value); errors++;
        end
        wait (received == SENT);
        repeat (100) @(posedge aclk);
        read64(12'h068, value); if (value != SENT) begin $display("ERROR tx log count %0d", value); errors++; end
        read64(12'h070, value); if (value != SENT) begin $display("ERROR rx log count %0d", value); errors++; end
        read64(12'h008, value); if (!value[0]) begin $display("ERROR link not up"); errors++; end
        read64(12'h0b0, value);
        if (value[31:0] != 1 || value[47:32] != TX_MAX || value[63:48] != 0) begin
            $display("ERROR transmit hold %h", value); errors++;
        end
        if (send_gaps != 0) begin $display("ERROR %0d gaps inside sent frames", send_gaps); errors++; end
        prev_tx = 0;
        for (int k = 0; k < SENT; k++) begin
            int frame;
            frame = k < OVERSIZE ? k : k + 1;
            write64(12'h078, k);
            read64(12'h088, tx_cycle);
            read64(12'h090, rx_first);
            read64(12'h098, rx_last);
            if (!(rx_first > tx_cycle && rx_last >= rx_first && tx_cycle >= prev_tx)) begin
                $display("ERROR log %0d: tx %0d rx %0d..%0d", k, tx_cycle, rx_first, rx_last); errors++;
            end
            // The send starts only after the host's last beat was taken.
            if (tx_cycle <= host_last[frame]) begin
                $display("ERROR frame %0d sent at %0d before its last host beat at %0d",
                         frame, tx_cycle, host_last[frame]); errors++;
            end
            if (rx_last - rx_first != 64'(beats_of(frame) - 1)) begin
                $display("ERROR log %0d: receive spans %0d cycles for %0d beats", k, rx_last - rx_first, beats_of(frame)); errors++;
            end
            prev_tx = tx_cycle;
            if (k == 0 || k == SENT - 1)
                $display("ROUND_TRIP frame %0d (%0d beats): %0d cycles first beat, %0d last beat",
                         frame, beats_of(frame), rx_first - tx_cycle, rx_last - tx_cycle);
        end
        write64(12'h080, 64'h100);
        read64(12'h068, value); if (value != 0) begin $display("ERROR log clear"); errors++; end
        // Unused offsets, including those next to the registers, read as
        // zero without an error; access counters count every transaction.
        read64(12'h0a0, prev_tx);
        read64(12'h0b8, value); if (value != 0) begin $display("ERROR unused 0x0b8 %h", value); errors++; end
        read64(12'h800, value); if (value != 0) begin $display("ERROR unused 0x800 %h", value); errors++; end
        read64(12'h0a0, value);
        if (value != prev_tx + 3) begin $display("ERROR control reads %0d after %0d", value, prev_tx); errors++; end
        read64(12'h0a8, prev_tx);
        write64(12'h0b0, 64'h1f);
        read64(12'h0b0, value); if (value[31:0] != 1) begin $display("ERROR 0x0b0 is writable %h", value); errors++; end
        write64(12'h080, 64'h1c, 8'h00);
        read64(12'h080, value); if (value != 0) begin $display("ERROR unstrobed write changed control %h", value); errors++; end
        write64(12'h080, 64'h1c, 8'h01);
        read64(12'h080, value); if (value != 64'h1c) begin $display("ERROR strobed write control %h", value); errors++; end
        write64(12'h080, 64'h0);
        read64(12'h0a8, value);
        if (value != prev_tx + 4) begin $display("ERROR control writes %0d after %0d", value, prev_tx); errors++; end
        if (errors != 0) $fatal(1, "peer_host_bridge_tb FAILED (%0d)", errors);
        $display("PASS peer_host_bridge_tb");
        $finish;
    end
    initial begin #5ms; $fatal(1, "timeout received=%0d", received); end
endmodule
