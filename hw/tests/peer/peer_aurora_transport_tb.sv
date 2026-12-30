`timescale 1ns / 1ps

import coyote_peer_pkg::*;

// Two peer transports joined by the Aurora link model. Checks the generic
// peer-link contract: byte-exact, ordered, complete frames within an epoch;
// lossless flow control under a stalled receiver; and that every loss
// (integrity, cable cut mid-frame, owner reset, oversize, hard error) ends
// the epoch without delivering a truncated, corrupted or duplicated frame,
// after which traffic resumes.
module peer_aurora_transport_tb;
    localparam int RX_FIFO_DEPTH = 128;
    localparam int RX_PAUSE_THRESHOLD = 64;
    localparam int COMMIT_DEPTH = 64;
    localparam int MAX_FRAME_BEATS = 32;
    localparam int MAX_FRAME_BYTES = MAX_FRAME_BEATS * 64;

    logic init_clk = 1'b0;
    logic aclk_a = 1'b0, aclk_b = 1'b0;
    logic uclk_a = 1'b0, uclk_b = 1'b0;
    always #5.0 init_clk = !init_clk;
    always #2.0 aclk_a = !aclk_a;
    always #2.0015 aclk_b = !aclk_b;
    always #1.2412 uclk_a = !uclk_a;
    always #1.2413 uclk_b = !uclk_b;

    logic aresetn_a = 1'b0, aresetn_b = 1'b0;
    logic sys_reset = 1'b1;

    // Fault injection
    logic cable_cut = 1'b0;
    logic corrupt_a_to_b = 1'b0, corrupt_b_to_a = 1'b0;
    logic hard_err_a = 1'b0, soft_err_b = 1'b0;

    // Core-side nets
    logic a_pma, a_rpb, b_pma, b_rpb;
    logic [255:0] a_tx_d, a_rx_d, b_tx_d, b_rx_d;
    logic [31:0]  a_tx_k, a_rx_k, b_tx_k, b_rx_k;
    logic a_tx_l, a_tx_v, a_tx_r, a_rx_l, a_rx_v;
    logic b_tx_l, b_tx_v, b_tx_r, b_rx_l, b_rx_v;
    logic [15:0] a_nfc_d, b_nfc_d;
    logic a_nfc_v, a_nfc_r, b_nfc_v, b_nfc_r;
    logic a_ch, b_ch, a_he, b_he, a_se, b_se, a_cv, a_cp, b_cv, b_cp;

    // Owner-side nets
    logic [511:0] a_s_d, b_s_d, a_m_d, b_m_d;
    logic [63:0]  a_s_k, b_s_k, a_m_k, b_m_k;
    logic a_s_l, a_s_v, a_s_r, a_m_l, a_m_v, a_m_r;
    logic b_s_l, b_s_v, b_s_r, b_m_l, b_m_v, b_m_r;
    peer_link_status_t st_a, st_b;
    peer_link_control_t ctl_a, ctl_b;

    peer_aurora_link_model #(.WIRE_NS(60.0), .LINK_UP_NS(300.0), .CRC_LATENCY(2), .CC_INTERVAL(997))
    inst_link (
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
        .cable_cut(cable_cut), .corrupt_a_to_b(corrupt_a_to_b), .corrupt_b_to_a(corrupt_b_to_a),
        .hard_err_a(hard_err_a), .soft_err_b(soft_err_b)
    );

    `define PEER_TRANSPORT(side, aclk_s, aresetn_s, uclk_s) \
    peer_aurora_transport #( \
        .INTEGRITY_CHECK(1'b1), .VERDICT_DELAY(5), \
        .RX_FIFO_DEPTH(RX_FIFO_DEPTH), .RX_PAUSE_THRESHOLD(RX_PAUSE_THRESHOLD), \
        .TX_FIFO_DEPTH(64), .COMMIT_DEPTH(COMMIT_DEPTH), .MAX_FRAME_BEATS(MAX_FRAME_BEATS), \
        .INIT_PMA_CYCLES(20), .INIT_RESET_CYCLES(40), .RETRAIN_HOLD_CYCLES(64), \
        .OPERATIONAL_DELAY(64), .NFC_REFRESH_CYCLES(16) \
    ) inst_``side ( \
        .init_clk(init_clk), .sys_reset(sys_reset), \
        .core_pma_init(side``_pma), .core_reset_pb(side``_rpb), .core_phy_ready(1'b1), \
        .user_clk(uclk_s), \
        .core_tx_tdata(side``_tx_d), .core_tx_tkeep(side``_tx_k), .core_tx_tlast(side``_tx_l), \
        .core_tx_tvalid(side``_tx_v), .core_tx_tready(side``_tx_r), \
        .core_rx_tdata(side``_rx_d), .core_rx_tkeep(side``_rx_k), .core_rx_tlast(side``_rx_l), \
        .core_rx_tvalid(side``_rx_v), \
        .core_nfc_tdata(side``_nfc_d), .core_nfc_tvalid(side``_nfc_v), .core_nfc_tready(side``_nfc_r), \
        .core_channel_up(side``_ch), .core_lane_up({4{side``_ch}}), .core_hard_err(side``_he), \
        .core_soft_err(side``_se), .core_crc_valid(side``_cv), .core_crc_pass(side``_cp), \
        .aclk(aclk_s), .aresetn(aresetn_s), \
        .s_send_tdata(side``_s_d), .s_send_tkeep(side``_s_k), .s_send_tlast(side``_s_l), \
        .s_send_tvalid(side``_s_v), .s_send_tready(side``_s_r), \
        .m_recv_tdata(side``_m_d), .m_recv_tkeep(side``_m_k), .m_recv_tlast(side``_m_l), \
        .m_recv_tvalid(side``_m_v), .m_recv_tready(side``_m_r), \
        .status(st_``side), .control(ctl_``side) \
    );

    `PEER_TRANSPORT(a, aclk_a, aresetn_a, uclk_a)
    `PEER_TRANSPORT(b, aclk_b, aresetn_b, uclk_b)

    // ------------------------------------------------------------------
    // Frame format: bytes 0-3 sequence, 4-7 length in bytes, then a pattern
    // derived from (sequence, offset).
    // ------------------------------------------------------------------
    function automatic logic [7:0] pattern(input int unsigned seq, input int unsigned offset);
        return 8'((seq * 7 + offset * 13 + (offset >> 6)) & 8'hff);
    endfunction

    function automatic logic [7:0] frame_byte(input int unsigned seq, input int unsigned len,
                                              input int unsigned offset);
        if (offset < 4) return 8'(seq >> (8 * offset));
        if (offset < 8) return 8'(len >> (8 * (offset - 4)));
        return pattern(seq, offset);
    endfunction

    // ------------------------------------------------------------------
    // Senders
    // ------------------------------------------------------------------
    logic send_enable_a = 1'b0, send_enable_b = 1'b0;
    // Nonzero: length of the next frame. Set by the sequence, cleared by the
    // sender when it starts that frame.
    int unsigned force_len_a = 0, force_len_b = 0;

    function automatic logic [31:0] lfsr_next(input logic [31:0] s);
        logic [31:0] x;
        x = s;
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        return x;
    endfunction

    `define PEER_SENDER(side, aclk_s, seed) \
    logic [31:0] side``_rng = seed; \
    int unsigned side``_len = 0, side``_off = 0, seq_``side = 0; \
    logic side``_busy = 1'b0; \
    always @(posedge aclk_s) begin \
        side``_rng <= lfsr_next(side``_rng); \
        if (side``_busy) begin \
            if (side``_s_v && side``_s_r) begin \
                if (side``_s_l) side``_busy <= 1'b0; \
                else side``_off <= side``_off + 64; \
            end \
        end else if (send_enable_``side && side``_rng[1:0] != 2'b00) begin \
            side``_busy <= 1'b1; \
            side``_off <= 0; \
            seq_``side <= seq_``side + 1; \
            if (force_len_``side != 0) begin \
                side``_len <= force_len_``side; \
                force_len_``side <= 0; \
            end else begin \
                side``_len <= 8 + (side``_rng >> 2) % (MAX_FRAME_BYTES - 8); \
            end \
        end \
    end \
    always_comb begin \
        side``_s_d = '0; side``_s_k = '0; \
        for (int i = 0; i < 64; i++) begin \
            if (side``_off + i < side``_len) begin \
                side``_s_d[8*i +: 8] = frame_byte(seq_``side, side``_len, side``_off + i); \
                side``_s_k[i] = 1'b1; \
            end \
        end \
        side``_s_l = side``_off + 64 >= side``_len; \
        side``_s_v = side``_busy; \
    end

    `PEER_SENDER(a, aclk_a, 32'h1234_5678)
    `PEER_SENDER(b, aclk_b, 32'h8765_4321)

    // ------------------------------------------------------------------
    // Receivers and checkers
    // ------------------------------------------------------------------
    logic stall_a = 1'b0, stall_b = 1'b0;
    logic [31:0] rrng_a = 32'h0bad_cafe, rrng_b = 32'hdead_beef;
    int errors = 0;

    `define PEER_CHECKER(side, aclk_s, st_s) \
    logic [7:0] side``_rx_bytes [$]; \
    int unsigned side``_last_seq = 0; \
    int unsigned side``_last_epoch = 0; \
    int unsigned side``_frames = 0; \
    int unsigned side``_gaps = 0; \
    always @(posedge aclk_s) begin \
        rrng_``side <= lfsr_next(rrng_``side); \
        side``_m_r <= !stall_``side && rrng_``side[2:0] != 3'b000; \
        if (side``_m_v && side``_m_r) begin \
            logic seen_end; \
            seen_end = 1'b0; \
            for (int i = 0; i < 64; i++) begin \
                if (side``_m_k[i]) begin \
                    if (seen_end) begin \
                        $display("ERROR %s: noncontiguous keep", `"side`"); errors++; \
                    end \
                    side``_rx_bytes.push_back(side``_m_d[8*i +: 8]); \
                end else seen_end = 1'b1; \
            end \
            if (!side``_m_l && side``_m_k != '1) begin \
                $display("ERROR %s: partial keep before final beat", `"side`"); errors++; \
            end \
            if (side``_m_l) begin \
                int unsigned seq, len; \
                seq = {side``_rx_bytes[3], side``_rx_bytes[2], side``_rx_bytes[1], side``_rx_bytes[0]}; \
                len = {side``_rx_bytes[7], side``_rx_bytes[6], side``_rx_bytes[5], side``_rx_bytes[4]}; \
                if (len != side``_rx_bytes.size()) begin \
                    $display("ERROR %s: frame seq %0d length %0d received %0d bytes", `"side`", seq, len, side``_rx_bytes.size()); \
                    errors++; \
                end else begin \
                    for (int i = 8; i < len; i++) \
                        if (side``_rx_bytes[i] != pattern(seq, i)) begin \
                            $display("ERROR %s: frame seq %0d byte %0d", `"side`", seq, i); errors++; break; \
                        end \
                end \
                if (st_s.epoch == side``_last_epoch) begin \
                    if (seq != side``_last_seq + 1) begin \
                        $display("ERROR %s: seq %0d after %0d within epoch %0d", `"side`", seq, side``_last_seq, st_s.epoch); \
                        errors++; \
                    end \
                end else begin \
                    if (seq <= side``_last_seq && side``_last_seq != 0) begin \
                        $display("ERROR %s: seq %0d not after %0d across epochs", `"side`", seq, side``_last_seq); \
                        errors++; \
                    end \
                    if (seq != side``_last_seq + 1) side``_gaps++; \
                end \
                side``_last_seq = seq; \
                side``_last_epoch = st_s.epoch; \
                side``_frames++; \
                side``_rx_bytes.delete(); \
            end \
        end \
    end

    // A receives B's frames, B receives A's frames.
    `PEER_CHECKER(a, aclk_a, st_a)
    `PEER_CHECKER(b, aclk_b, st_b)

    // ------------------------------------------------------------------
    // Sequence
    // ------------------------------------------------------------------
    task automatic dump_status();
        $display("STATUS a: up=%0d ch=%0d epoch=%0d fault=%h last=%h tx_frames=%0d tx_beats=%0d disc=%0d rx_frames=%0d rx_beats=%0d drop=%0d pauses=%0d hw=%0d",
                 st_a.link_up, st_a.channel_up, st_a.epoch, st_a.fault, st_a.last_fault, st_a.tx_frames, st_a.tx_beats,
                 st_a.tx_discarded_beats, st_a.rx_frames, st_a.rx_beats, st_a.rx_dropped_frames, st_a.pause_requests, st_a.rx_buffer_high_water);
        $display("STATUS b: up=%0d ch=%0d epoch=%0d fault=%h last=%h tx_frames=%0d tx_beats=%0d disc=%0d rx_frames=%0d rx_beats=%0d drop=%0d pauses=%0d hw=%0d",
                 st_b.link_up, st_b.channel_up, st_b.epoch, st_b.fault, st_b.last_fault, st_b.tx_frames, st_b.tx_beats,
                 st_b.tx_discarded_beats, st_b.rx_frames, st_b.rx_beats, st_b.rx_dropped_frames, st_b.pause_requests, st_b.rx_buffer_high_water);
    endtask

    task automatic wait_up(input string what, input int unsigned min_epoch_a, input int unsigned min_epoch_b);
        int unsigned t;
        t = 0;
        while (!(st_a.link_up && st_b.link_up && st_a.epoch >= min_epoch_a && st_b.epoch >= min_epoch_b)) begin
            @(posedge aclk_a);
            t++;
            if (t > 200000) begin
                dump_status();
                $fatal(1, "timeout waiting for link (%s)", what);
            end
        end
    endtask

    task automatic wait_frames(input string what, input int unsigned n_a, input int unsigned n_b);
        int unsigned t;
        t = 0;
        while (a_frames < n_a || b_frames < n_b) begin
            @(posedge aclk_a);
            t++;
            if (t > 2000000) begin
                dump_status();
                $fatal(1, "timeout waiting for frames (%s): a=%0d/%0d b=%0d/%0d",
                       what, a_frames, n_a, b_frames, n_b);
            end
        end
    endtask

    task automatic expect_fault(input string what, peer_link_status_t st, input int bit_index);
        if (!st.last_fault[bit_index]) begin
            $display("ERROR %s: last_fault %h lacks bit %0d", what, st.last_fault, bit_index);
            errors++;
        end
    endtask

    int unsigned epoch_a0, epoch_b0, frames_a0, frames_b0, gaps_b0;

    initial begin
        ctl_a = '0;
        ctl_b = '0;
        repeat (20) @(posedge init_clk);
        sys_reset = 1'b0;
        aresetn_a = 1'b1;
        aresetn_b = 1'b1;

        wait_up("bring-up", 1, 1);
        $display("PHASE bring-up epoch a=%0d b=%0d", st_a.epoch, st_b.epoch);

        // Bidirectional random traffic, receivers randomly stalled.
        send_enable_a = 1'b1;
        send_enable_b = 1'b1;
        wait_frames("bidirectional", 300, 300);
        if (a_gaps != 0 || b_gaps != 0 || st_a.epoch != 1 || st_b.epoch != 1) begin
            $display("ERROR bidirectional: gaps a=%0d b=%0d epochs %0d %0d", a_gaps, b_gaps, st_a.epoch, st_b.epoch);
            errors++;
        end
        $display("PHASE bidirectional frames a=%0d b=%0d", a_frames, b_frames);

        // Maximum backpressure: B's consumer stops while A keeps sending.
        stall_b = 1'b1;
        repeat (20000) @(posedge aclk_b);
        if (!st_b.link_up || st_b.fault != 0) begin
            $display("ERROR backpressure: link/fault b up=%0d fault=%h", st_b.link_up, st_b.fault);
            errors++;
        end
        if (st_b.pause_requests == 0) begin
            $display("ERROR backpressure: no pause request");
            errors++;
        end
        if (st_b.rx_buffer_high_water >= 16'(RX_FIFO_DEPTH)) begin
            $display("ERROR backpressure: receive buffer high water %0d", st_b.rx_buffer_high_water);
            errors++;
        end
        $display("PHASE backpressure pauses=%0d pause_cycles=%0d high_water=%0d/%0d",
                 st_b.pause_requests, st_b.pause_cycles, st_b.rx_buffer_high_water, RX_FIFO_DEPTH);
        frames_b0 = b_frames;
        stall_b = 1'b0;
        wait_frames("after backpressure", 0, frames_b0 + 200);
        if (b_gaps != 0 || st_b.epoch != 1) begin
            $display("ERROR backpressure: frames lost (gaps %0d, epoch %0d)", b_gaps, st_b.epoch);
            errors++;
        end

        // Integrity failure on A -> B.
        epoch_a0 = st_a.epoch;
        epoch_b0 = st_b.epoch;
        @(posedge uclk_a) corrupt_a_to_b = 1'b1;
        @(posedge uclk_a) corrupt_a_to_b = 1'b0;
        wait_up("integrity recovery", epoch_a0 + 1, epoch_b0 + 1);
        expect_fault("integrity", st_b, PEER_FAULT_INTEGRITY);
        frames_a0 = a_frames;
        frames_b0 = b_frames;
        wait_frames("after integrity", frames_a0 + 100, frames_b0 + 100);
        $display("PHASE integrity epoch a=%0d b=%0d last_fault b=%h integrity_errors=%0d dropped=%0d",
                 st_a.epoch, st_b.epoch, st_b.last_fault, st_b.integrity_errors, st_b.rx_dropped_frames);
        if (st_b.integrity_errors == 0) begin
            $display("ERROR integrity: not counted");
            errors++;
        end

        // Cable cut in the middle of a long frame.
        epoch_a0 = st_a.epoch;
        epoch_b0 = st_b.epoch;
        force_len_a = MAX_FRAME_BYTES;
        wait (a_busy && a_len == MAX_FRAME_BYTES && a_off >= 64 * 8);
        cable_cut = 1'b1;
        repeat (500) @(posedge aclk_a);
        cable_cut = 1'b0;
        wait_up("cable recovery", epoch_a0 + 1, epoch_b0 + 1);
        expect_fault("cable a", st_a, PEER_FAULT_CHANNEL_DOWN);
        expect_fault("cable b", st_b, PEER_FAULT_CHANNEL_DOWN);
        frames_a0 = a_frames;
        frames_b0 = b_frames;
        wait_frames("after cable", frames_a0 + 100, frames_b0 + 100);
        $display("PHASE cable epoch a=%0d b=%0d tx_discarded a=%0d", st_a.epoch, st_b.epoch, st_a.tx_discarded_beats);

        // Owner reset request on A.
        epoch_a0 = st_a.epoch;
        epoch_b0 = st_b.epoch;
        ctl_a.reset_request = 1'b1;
        repeat (10) @(posedge aclk_a);
        ctl_a.reset_request = 1'b0;
        wait_up("reset request recovery", epoch_a0 + 1, epoch_b0 + 1);
        expect_fault("reset request", st_a, PEER_FAULT_RESET_REQUEST);
        frames_a0 = a_frames;
        frames_b0 = b_frames;
        wait_frames("after reset", frames_a0 + 100, frames_b0 + 100);
        $display("PHASE reset-request epoch a=%0d b=%0d", st_a.epoch, st_b.epoch);

        // Oversize frame A -> B.
        epoch_a0 = st_a.epoch;
        epoch_b0 = st_b.epoch;
        force_len_a = MAX_FRAME_BYTES + 4 * 64;
        wait_up("oversize recovery", epoch_a0 + 1, epoch_b0 + 1);
        expect_fault("oversize", st_b, PEER_FAULT_OVERSIZE_FRAME);
        frames_a0 = a_frames;
        frames_b0 = b_frames;
        wait_frames("after oversize", frames_a0 + 100, frames_b0 + 100);
        $display("PHASE oversize epoch a=%0d b=%0d", st_a.epoch, st_b.epoch);

        // Hard error at A; a soft error at B is counted without a fault.
        epoch_a0 = st_a.epoch;
        epoch_b0 = st_b.epoch;
        @(posedge uclk_b) soft_err_b = 1'b1;
        @(posedge uclk_b) soft_err_b = 1'b0;
        repeat (100) @(posedge aclk_b);
        if (st_b.soft_errors == 0 || st_b.epoch != epoch_b0) begin
            $display("ERROR soft error: count %0d epoch %0d", st_b.soft_errors, st_b.epoch);
            errors++;
        end
        @(posedge uclk_a) hard_err_a = 1'b1;
        @(posedge uclk_a) hard_err_a = 1'b0;
        wait_up("hard error recovery", epoch_a0 + 1, epoch_b0 + 1);
        expect_fault("hard error", st_a, PEER_FAULT_HARD_ERROR);
        frames_a0 = a_frames;
        frames_b0 = b_frames;
        wait_frames("after hard error", frames_a0 + 100, frames_b0 + 100);
        $display("PHASE hard-error epoch a=%0d b=%0d", st_a.epoch, st_b.epoch);

        send_enable_a = 1'b0;
        send_enable_b = 1'b0;
        repeat (5000) @(posedge aclk_a);
        $display("SUMMARY a: rx_frames=%0d dropped=%0d tx_frames=%0d discarded=%0d epochs_ended=%0d",
                 st_a.rx_frames, st_a.rx_dropped_frames, st_a.tx_frames, st_a.tx_discarded_beats, st_a.epochs_ended);
        $display("SUMMARY b: rx_frames=%0d dropped=%0d tx_frames=%0d discarded=%0d epochs_ended=%0d",
                 st_b.rx_frames, st_b.rx_dropped_frames, st_b.tx_frames, st_b.tx_discarded_beats, st_b.epochs_ended);
        $display("SUMMARY checked frames a=%0d b=%0d", a_frames, b_frames);
        if (errors != 0)
            $fatal(1, "peer_aurora_transport_tb FAILED with %0d errors", errors);
        $display("PASS peer_aurora_transport_tb");
        $finish;
    end

    initial begin
        #20ms;
        $fatal(1, "global timeout");
    end
endmodule
