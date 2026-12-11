/**
 * QLINK PHY backend: raw GTY transceiver, its clocking and bring-up FSM.
 *
 * Single GTY lane, 12.5 Gbps, RAW encoding (no 8B/10B, no comma detector, no
 * gearbox), 32-bit user datapath at 390.625 MHz from a 156.25 MHz reference,
 * TX and RX buffers bypassed. All framing lives in qlink_framer_raw, the same
 * module the testbenches exercise; keep it out of this file so simulation
 * keeps testing what is synthesised.
 *
 * Port names follow the generated wrapper (gtwizard_ultrascale 1.7, GTYE4).
 */

module qlink_phy_gty (
    // Free-running clock for the GT reset controller. Must match
    // CONFIG.FREERUN_FREQUENCY in qlink_infrastructure.tcl.
    input  logic          freerun_clk,
    input  logic          rstn,
    // UG578 LOOPBACK[2:0], quasi-static in the freerun_clk domain.
    //   000 normal  001 near PCS  010 near PMA  100 far PCS  110 far PMA
    // Comparing RTT under 010 against 000 splits the latency budget into "our
    // GT" and "wire + far card" without a second bitstream.
    input  logic [2:0]    loopback_sel,

    output logic          user_clk,      // TX domain (local)
    output logic          rx_clk,        // RX domain (recovered)
    output logic          link_up,       // user_clk domain
    // rx_clk domain; reaches software as STATUS[4:1].
    //   [0] rx_aligned           framer's rxslide hunt has lock (live)
    //   [1] ber_count != 0       any idle bit error since the link came up
    //   [2] ber_count >= 256     erroring continuously, not a bring-up glitch
    //   [3] buffbypass_rx_error  RX buffer-bypass alignment failed
    output logic [3:0]    phy_dbg,

    // ---- qlink_link side: 32-bit words ----
    input  logic [31:0]   phy_tx_data,
    input  logic          phy_tx_valid,
    input  logic          phy_tx_last,
    output logic          phy_tx_ready,
    input  logic [31:0]   phy_tx_hdr,
    input  logic [31:0]   phy_tx_cks,
    output logic [31:0]   phy_rx_data,
    output logic          phy_rx_valid,
    output logic          phy_rx_eof,
    output logic [31:0]   phy_rx_hdr,
    output logic          phy_rx_sof,
    output logic [31:0]   phy_rx_cks,

    // ---- GT pins ----
    input  logic          gt_refclk,     // from IBUFDS_GTE4, 156.25 MHz
    input  logic          gt_rxp, gt_rxn,
    output logic          gt_txp, gt_txn
);

    // ---------------------------------------------------------------- GT
    logic        txoutclk, rxoutclk, txusrclk, rxusrclk;
    logic        gtwiz_reset_all;
    logic        tx_done, rx_done;
    logic        buffbypass_tx_done, buffbypass_tx_error;
    logic        buffbypass_rx_done, buffbypass_rx_error;
    logic        buffbypass_rx_done_s;
    logic        txpmaresetdone;

    logic [31:0] gt_txdata, gt_rxdata;
    logic        gt_rxslide, rx_aligned_raw;
    logic [15:0] ber_count;

    // DIV=0: the wizard sources TXOUTCLK from TXPROGDIVCLK, already 390.625 MHz
    // at this line rate and width (the generated OOC constraints put period
    // 2.56 on all four usrclk ports). Check this first if the link never comes
    // up; it is the most version-sensitive line in the file.
    BUFG_GT bufg_tx (.I(txoutclk), .CE(1'b1), .CEMASK(1'b0), .CLR(1'b0),
                     .CLRMASK(1'b0), .DIV(3'd0), .O(txusrclk));
    assign user_clk = txusrclk;

    // With the RX elastic buffer bypassed, RXUSRCLK must be the recovered clock.
    BUFG_GT bufg_rx (.I(rxoutclk), .CE(1'b1), .CEMASK(1'b0), .CLR(1'b0),
                     .CLRMASK(1'b0), .DIV(3'd0), .O(rxusrclk));
    assign rx_clk = rxusrclk;

    // rstn_rx follows the GT RX reset, not just rstn. Any GT RX reset re-locks
    // the CDR on a fresh bit phase (wrong 31 times in 32), and the only thing
    // that makes the framer re-hunt is this reset. Without rx_done here a
    // loopback change (`qlink bench -l 2`, the first bring-up command), a cable
    // re-plug or a peer restart leaves the framer in A_LOCKED on a stale
    // alignment, and link_up rises on a dead link with every status bit healthy.
    logic rstn_rx, link_up_rx;

    xpm_cdc_async_rst #(.DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(0))
        inst_rstn_rx (.src_arst(rstn && rx_done), .dest_clk(rxusrclk), .dest_arst(rstn_rx));
    xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(0))
        inst_lu_rx (.src_clk(txusrclk), .src_in(link_up),
                    .dest_clk(rxusrclk), .dest_out(link_up_rx));

    logic rx_aligned_s;

    // ------------------------------------------------- loopback + GT reset
    // UG578: the datapath must be reset after a loopback change, so every change
    // pulses gtwiz_reset_all for 256 freerun cycles. lb_q is what reaches the
    // GT, so pin and reset move together. Declared above the GT instance so the
    // implicit-net rule cannot turn it into an undriven 1-bit wire.
    logic [2:0] lb_q;
    logic [7:0] lb_rst_cnt;

    always_ff @(posedge freerun_clk) begin
        if (!rstn) begin
            lb_q       <= 3'b000;
            lb_rst_cnt <= '0;
        end else begin
            lb_q <= loopback_sel;
            if (lb_q != loopback_sel)      lb_rst_cnt <= 8'hFF;
            else if (lb_rst_cnt != 8'd0)   lb_rst_cnt <= lb_rst_cnt - 8'd1;
        end
    end

    qlink_gty inst_gt (
        .gtwiz_userclk_tx_active_in         (txpmaresetdone),
        // Same clock as TX, so the same condition.
        .gtwiz_userclk_rx_active_in         (txpmaresetdone),
        .gtwiz_buffbypass_tx_reset_in       (~rstn),
        .gtwiz_buffbypass_tx_start_user_in  (1'b0),
        .gtwiz_buffbypass_tx_done_out       (buffbypass_tx_done),
        .gtwiz_buffbypass_tx_error_out      (buffbypass_tx_error),
        .gtwiz_buffbypass_rx_reset_in       (~rstn),
        .gtwiz_buffbypass_rx_start_user_in  (1'b0),
        .gtwiz_buffbypass_rx_done_out       (buffbypass_rx_done),
        .gtwiz_buffbypass_rx_error_out      (buffbypass_rx_error),
        .gtwiz_reset_clk_freerun_in         (freerun_clk),
        .gtwiz_reset_all_in                 (gtwiz_reset_all),
        .gtwiz_reset_tx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_tx_datapath_in         (1'b0),
        .gtwiz_reset_rx_pll_and_datapath_in (1'b0),
        .gtwiz_reset_rx_datapath_in         (1'b0),
        .gtwiz_reset_rx_cdr_stable_out      (),
        .gtwiz_reset_tx_done_out            (tx_done),
        .gtwiz_reset_rx_done_out            (rx_done),
        .gtwiz_userdata_tx_in               (gt_txdata),
        .gtwiz_userdata_rx_out              (gt_rxdata),
        .gtrefclk00_in                      (gt_refclk),
        .qpll0outclk_out                    (),
        .qpll0outrefclk_out                 (),
        .gtyrxn_in                          (gt_rxn),
        .gtyrxp_in                          (gt_rxp),
        .loopback_in                        (lb_q),
        .rxbufstatus_out                    (),
        .rxslide_in                         (gt_rxslide),
        .rxusrclk_in                        (rxusrclk),
        .rxusrclk2_in                       (rxusrclk),
        .txusrclk_in                        (txusrclk),
        .txusrclk2_in                       (txusrclk),
        .gtpowergood_out                    (),
        .gtytxn_out                         (gt_txn),
        .gtytxp_out                         (gt_txp),
        .rxoutclk_out                       (rxoutclk),
        .rxpmaresetdone_out                 (),
        .txoutclk_out                       (txoutclk),
        .txpmaresetdone_out                 (txpmaresetdone),
        .txprgdivresetdone_out              ()
    );

    assign gtwiz_reset_all = ~rstn || (lb_rst_cnt != 8'd0);

    xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1))
        inst_bp_s (.src_clk(rxusrclk), .src_in(buffbypass_rx_done),
                   .dest_clk(txusrclk), .dest_out(buffbypass_rx_done_s));

    // ---------------------------------------------------- bring-up FSM
    // GT resets done, TX buffer bypass converged, then word alignment held for
    // ALIGN_DWELL cycles so link_up does not flap while the framer hunts.
    localparam int ALIGN_DWELL = 1024;

    typedef enum logic [1:0] { L_RESET, L_WAIT_GT, L_ALIGN, L_UP } lnk_e;
    lnk_e        lnk_state;
    logic [15:0] align_cnt;

    always_ff @(posedge user_clk) begin
        if (!rstn) begin
            lnk_state <= L_RESET;
            align_cnt <= '0;
            link_up   <= 1'b0;
        end else begin
            link_up <= (lnk_state == L_UP);
            case (lnk_state)
                L_RESET: lnk_state <= L_WAIT_GT;

                L_WAIT_GT:
                    if (tx_done && rx_done && buffbypass_tx_done && !buffbypass_tx_error
                                           && buffbypass_rx_done_s) begin
                        align_cnt <= '0;
                        lnk_state <= L_ALIGN;
                    end

                L_ALIGN: begin
                    if (!rx_aligned_s) align_cnt <= '0;
                    else if (align_cnt == ALIGN_DWELL[15:0])  lnk_state <= L_UP;
                    else                                      align_cnt <= align_cnt + 16'd1;
                    if (!tx_done || !rx_done) lnk_state <= L_WAIT_GT;
                end

                // Losing rx_aligned means the framer re-hunted: everything in
                // flight is suspect, so drop the link.
                L_UP:
                    if (!tx_done || !rx_done || !rx_aligned_s)
                        lnk_state <= L_WAIT_GT;

                default: lnk_state <= L_RESET;
            endcase
        end
    end

    // ------------------------------------------------------------ framing
    qlink_framer_raw inst_framer (
        .clk_tx       (txusrclk),
        .rstn_tx      (rstn),
        .link_up_tx   (link_up),
        .phy_tx_data  (phy_tx_data),
        .phy_tx_valid (phy_tx_valid),
        .phy_tx_last  (phy_tx_last),
        .phy_tx_ready (phy_tx_ready),
        .phy_tx_hdr   (phy_tx_hdr),
        .phy_tx_cks   (phy_tx_cks),
        .gt_txdata    (gt_txdata),
        .clk_rx       (rxusrclk),
        .rstn_rx      (rstn_rx),
        .link_up_rx   (link_up_rx),
        .phy_rx_data  (phy_rx_data),
        .phy_rx_valid (phy_rx_valid),
        .phy_rx_eof   (phy_rx_eof),
        .phy_rx_err   (),
        .phy_rx_hdr   (phy_rx_hdr),
        .phy_rx_sof   (phy_rx_sof),
        .phy_rx_cks   (phy_rx_cks),
        .gt_rxdata    (gt_rxdata),
        .rxslide      (gt_rxslide),
        .rx_aligned   (rx_aligned_raw),
        .ber_count    (ber_count),
        .dbg          ()
    );

    xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1))
        inst_al_s (.src_clk(rxusrclk), .src_in(rx_aligned_raw),
                   .dest_clk(txusrclk), .dest_out(rx_aligned_s));

    // buffbypass_rx_error is reported rather than gating link_up: if the wizard
    // ever raised it spuriously or stickily the link would never come up, which
    // is indistinguishable from a dead cable. Promote it into L_WAIT_GT once
    // hardware shows it behaves. Only magnitude bits fit: the shell->vFPGA
    // status path is 1+4 wires, fixed in the shared templates.
    assign phy_dbg = {buffbypass_rx_error,
                      (ber_count >= 16'd256),
                      (ber_count != 16'd0),
                      rx_aligned_raw};

endmodule
