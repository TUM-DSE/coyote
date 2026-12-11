/**
 * qlink_framer_raw: alignment from every offset, and loss-of-alignment recovery.
 * (Frame round-trip through the framer is covered by tb_qlink Test 1.)
 *
 * The wire is modelled as a barrel shifter whose offset is set per test, and
 * rxslide DECREMENTS that offset by one -- which is what the GT's PCS slide
 * actually does. Starting at every one of the 32 offsets proves the aligner
 * converges regardless of where the deserialiser happens to land at power-on.
 *
 * An aligner that works from offset 0 and nowhere else passes a naive test and
 * fails on hardware every time but one in 32.
 */
`timescale 1ns/1ps
module tb_qlink_raw;
    logic clk = 0, rstn = 0;
    always #1.28 clk = ~clk;          // 390.625 MHz

    logic [31:0] a_tx, b_rx, prev;
    int          offset;
    int          offset_load;
    logic        offset_load_en;

    // Bit-rotating wire. offset=0 is aligned.
    always_ff @(posedge clk) prev <= a_tx;
    // Operand order is only valid because TX idles on a constant W_ALIGN and lock
    // happens at offset 0; to inject errors into varying data at offset k, use
    // {prev[k-1:0], a_tx[31:k]}.
    always_comb b_rx = (offset == 0) ? a_tx
                     : ((a_tx << (32-offset)) | (prev >> offset));

    logic [31:0] ptx_data; logic ptx_valid, ptx_last, ptx_ready;
    logic [31:0] ptx_hdr, ptx_cks;
    logic [31:0] prx_data; logic prx_valid, prx_eof, prx_sof, prx_err;
    logic [31:0] prx_hdr, prx_cks;
    logic        slide, aligned;
    logic [15:0] ber;
    logic [1:0]  dbg;

    // LOSS_COUNT shortened from 16384 so Test 2 is fast (the mechanism, not the
    // threshold, is under test). PAYLOAD_WORDS=4 keeps the stimulus short.
    qlink_framer_raw #(.LOSS_COUNT(64), .PAYLOAD_WORDS(4)) u_framer (
        .clk_tx(clk), .rstn_tx(rstn), .link_up_tx(1'b1),
        .phy_tx_data(ptx_data), .phy_tx_valid(ptx_valid),
        .phy_tx_last(ptx_last), .phy_tx_ready(ptx_ready),
        .phy_tx_hdr(ptx_hdr), .phy_tx_cks(ptx_cks),
        .gt_txdata(a_tx),
        .clk_rx(clk), .rstn_rx(rstn), .link_up_rx(1'b1),
        .phy_rx_data(prx_data), .phy_rx_valid(prx_valid),
        .phy_rx_eof(prx_eof), .phy_rx_err(prx_err),
        .phy_rx_hdr(prx_hdr), .phy_rx_sof(prx_sof),
        .phy_rx_cks(prx_cks),
        .gt_rxdata(b_rx), .rxslide(slide), .rx_aligned(aligned),
        .ber_count(ber), .dbg(dbg)
    );

    // `offset` has ONE writer (this block): the stimulus requests loads via
    // offset_load_en. A second procedural writer is an LRM error / a race.
    //
    // ONE SLIDE PER PULSE, NOT PER CYCLE. UG578: RXSLIDE is held >=2 RXUSRCLK2
    // cycles per one-bit slide. A level-sensitive model steps two bits per
    // pulse, so only even offsets are reachable and 16 of 32 never lock -- a
    // model defect that reads as a DUT defect.
    logic slide_q;
    always @(posedge clk) begin
        slide_q <= slide;
        if (offset_load_en)          offset <= offset_load;
        else if (slide && !slide_q)  offset <= (offset + 31) % 32;
    end

    int locked_from = 0, failed_from = 0;
    int max_lock_cycles = 0;

    initial begin
        ptx_data = '0; ptx_valid = 0; ptx_last = 0;
        ptx_hdr = 32'h12345678;
        ptx_cks = 32'hABCDEF01;
        offset_load_en = 1'b0;

        $display("\n=== Test 1: aligner converges from all 32 bit offsets ===");
        for (int off = 0; off < 32; off++) begin
            automatic longint t_start;
            rstn = 0;
            // Hold the load across the whole reset window: a 1-cycle pulse races
            // the clocked reader on the clearing edge.
            offset_load = off; offset_load_en = 1'b1;
            repeat (5) @(posedge clk);  // same 5-cycle reset window as before
            offset_load_en = 1'b0;
            rstn = 1;
            t_start = $time;
            fork
                begin : wait_lock
                    wait (aligned === 1'b1);
                    locked_from++;
                    if (($time - t_start) / 2.56 > max_lock_cycles)
                        max_lock_cycles = ($time - t_start) / 2.56;
                    disable timeout;
                end
                begin : timeout
                    repeat (4000) @(posedge clk);
                    failed_from++;
                    $display("  offset %0d: NEVER LOCKED", off);
                    disable wait_lock;
                end
            join
        end
        $display("  locked from %0d/32 offsets", locked_from);
        $display("  worst-case convergence: %0d clk cycles", max_lock_cycles);
        if (locked_from == 32) $display("  PASS");
        else $display("  *** FAIL: %0d offsets never locked ***", failed_from);

        repeat (100) @(posedge clk);
        if (ber == 0) $display("  PASS: ber_count=0 while locked on idle");
        else $display("  *** FAIL: ber_count=%0d while locked on idle ***", ber);

        // ------------------------------------------------------------------
        // Test 2 exists because the ORIGINAL loss-of-lock detector could never
        // fire. Both of its branches were gated on rx_is_align, but when word
        // alignment is genuinely lost every word is a ROTATION of W_ALIGN, and
        // no non-zero rotation of 5C3D_2A96 equals itself (tb_qlink_align
        // proves this). So rx_is_align was pinned false, rx_aligned could never
        // fall, and on hardware the framer would keep asserting alignment it no
        // longer had -- link_up would rise on a dead link with every diagnostic
        // bit reading healthy.
        //
        // The distinguishing feature of this test is that it does NOT touch
        // rstn. A reset makes any implementation re-hunt and proves nothing;
        // the whole failure was that nothing on hardware pulses rstn_rx when
        // the CDR silently re-locks on a new bit phase.
        $display("\n=== Test 2: alignment lost mid-run, WITHOUT a reset ===");
        begin
            automatic longint t_lost, t_relock;
            automatic bit ok = 1;

            if (aligned !== 1'b1) begin
                $display("  *** FAIL: not aligned going in");
                ok = 0;
            end

            // Shove the word boundary sideways while the link is up and locked.
            // rstn stays high throughout.
            @(posedge clk);
            offset_load = (offset + 5) % 32; offset_load_en = 1'b1;
            @(posedge clk);
            @(posedge clk);
            offset_load_en = 1'b0;

            t_lost = $time;
            fork
                begin wait (aligned === 1'b0); end
                begin repeat (20000) @(posedge clk); end
            join_any
            disable fork;

            if (aligned !== 1'b0) begin
                $display("  *** FAIL: rx_aligned never fell -- the framer still claims alignment it does not have");
                ok = 0;
            end else begin
                $display("  loss detected after %0d ns", $time - t_lost);
                t_relock = $time;
                fork
                    begin wait (aligned === 1'b1); end
                    begin repeat (20000) @(posedge clk); end
                join_any
                disable fork;

                if (aligned !== 1'b1) begin
                    $display("  *** FAIL: never re-locked after detecting loss");
                    ok = 0;
                end else begin
                    $display("  re-locked after a further %0d ns", $time - t_relock);
                end
            end

            if (ok) $display("  PASS: detected loss of alignment and re-hunted with no reset");
            else    $display("  *** FAIL ***");
        end

        $display("\nDone.");
        $finish;
    end

    initial begin
        #2000000;
        $display("*** TIMEOUT ***");
        $finish;
    end
endmodule
