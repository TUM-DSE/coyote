/**
 * QLINK GTY wrapper: shell-side integration of the raw-GT PHY.
 *
 * Presents the same 256-bit AXI4-Stream pair aurora_module presents, so the
 * dynamic_top / user_wrapper / user_logic templates carry the same wires, but
 * THE STREAMS ARE NOT IN aclk:
 *
 *   s_qlink_tx  is in the tx_clk domain (txusrclk, 390.625 MHz, local)
 *   m_qlink_rx  is in the rx_clk domain (rxusrclk, recovered from the peer)
 *
 * Both clocks are exported so the vFPGA runs the protocol core on them
 * directly; a fabric CDC FIFO here costs ~25 ns per crossing. Wiring either
 * stream to aclk logic without a crossing corrupts data silently, because an
 * AXI4S interface carries no clock.
 *
 * Only channel_up / lane_up are synchronised into aclk: the CSR block that
 * reads them must keep working when the GT has no clock at all.
 */

module qlink_gty_wrapper #(
    // Build-time near-end PMA loopback. Software cannot talk such an image out
    // of loopback, which is useful when the CSR path itself is being debugged.
    parameter int LOOPBACK = 0
) (
    input  logic                init_clk,     // 100 MHz free-running (dclk)
    input  logic                sys_reset,    // active high, sync to init_clk
    input  logic                aclk,
    input  logic                aresetn,

    // QSFP1 reference clock and one serial lane
    input  logic                gt_refclk_p,
    input  logic                gt_refclk_n,
    input  logic                gt_rxp_in,
    input  logic                gt_rxn_in,
    output logic                gt_txp_out,
    output logic                gt_txn_out,

    // GT user clocks and their resets, exported to the vFPGA.
    output logic                tx_clk,
    output logic                rx_clk,
    output logic                tx_rstn,
    output logic                rx_rstn,

    // 32-bit protocol words in the low bits of a 256-bit AXI4-Stream.
    AXI4S.m                     m_qlink_rx,   // rx_clk domain
    AXI4S.s                     s_qlink_tx,   // tx_clk domain

    // GT loopback select (aclk domain, quasi-static). See qlink_phy_gty.
    input  logic [2:0]          loopback_sel,

    output logic                channel_up,   // aclk domain
    output logic [3:0]          lane_up       // aclk domain, carries phy_dbg
);

    // ------------------------------------------------------------ refclk
    logic gt_refclk;
    IBUFDS_GTE4 #(
        .REFCLK_EN_TX_PATH  (1'b0),
        .REFCLK_HROW_CK_SEL (2'b00),
        .REFCLK_ICNTL_RX    (2'b00)
    ) inst_refclk_buf (
        .I     (gt_refclk_p),
        .IB    (gt_refclk_n),
        .CEB   (1'b0),
        .O     (gt_refclk),
        .ODIV2 ()
    );

    // ------------------------------------------------------- PHY signals
    logic        user_clk, rx_clk_i, link_up;
    logic [3:0]  phy_dbg;
    logic [31:0] phy_tx_data, phy_rx_data;
    logic        phy_tx_valid, phy_tx_last, phy_tx_ready;
    logic [31:0] phy_tx_hdr, phy_tx_cks;
    logic        phy_rx_valid, phy_rx_eof, phy_rx_sof;
    logic [31:0] phy_rx_hdr, phy_rx_cks;

    logic [2:0]  lb_sel_sync, lb_sel_eff;

    xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(3))
        inst_lb_cdc (.src_clk(aclk), .src_in(loopback_sel),
                     .dest_clk(init_clk), .dest_out(lb_sel_sync));

    assign lb_sel_eff = (LOOPBACK != 0) ? 3'b010 : lb_sel_sync;

    qlink_phy_gty inst_phy (
        .freerun_clk  (init_clk),
        .rstn         (~sys_reset),
        .loopback_sel (lb_sel_eff),
        .user_clk     (user_clk),
        .rx_clk       (rx_clk_i),
        .link_up      (link_up),
        .phy_dbg      (phy_dbg),
        .phy_tx_data  (phy_tx_data),
        .phy_tx_valid (phy_tx_valid),
        .phy_tx_last  (phy_tx_last),
        .phy_tx_ready (phy_tx_ready),
        .phy_tx_hdr   (phy_tx_hdr),
        .phy_tx_cks   (phy_tx_cks),
        .phy_rx_data  (phy_rx_data),
        .phy_rx_valid (phy_rx_valid),
        .phy_rx_eof   (phy_rx_eof),
        .phy_rx_hdr   (phy_rx_hdr),
        .phy_rx_cks   (phy_rx_cks),
        .phy_rx_sof   (phy_rx_sof),
        .gt_refclk    (gt_refclk),
        .gt_rxp       (gt_rxp_in),
        .gt_rxn       (gt_rxn_in),
        .gt_txp       (gt_txp_out),
        .gt_txn       (gt_txn_out)
    );

    assign tx_clk = user_clk;
    assign rx_clk = rx_clk_i;

    // Async assert, synchronous release in the destination domain: the vFPGA
    // must not leave reset on a clock edge that does not exist yet.
    xpm_cdc_async_rst #(
        .DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(0)
    ) inst_tx_rstn_cdc (
        .src_arst  (aresetn),
        .dest_clk  (user_clk),
        .dest_arst (tx_rstn)
    );

    xpm_cdc_async_rst #(
        .DEST_SYNC_FF(4), .RST_ACTIVE_HIGH(0)
    ) inst_rx_rstn_cdc (
        .src_arst  (aresetn),
        .dest_clk  (rx_clk_i),
        .dest_arst (rx_rstn)
    );

    // ------------------------------------------------- status into aclk
    xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(0))
        inst_linkup_cdc (.src_clk(user_clk), .src_in(link_up),
                         .dest_clk(aclk), .dest_out(channel_up));

    // One lane only, so lane_up carries the PHY diagnostics instead (bit
    // meanings at qlink_phy_gty.phy_dbg). Independent slow flags, so a plain
    // array_single is right.
    xpm_cdc_array_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1), .WIDTH(4))
        inst_dbg_cdc (.src_clk(rx_clk_i), .src_in(phy_dbg),
                      .dest_clk(aclk), .dest_out(lane_up));

    // ------------------------------------------- streams, no CDC anywhere
    //   TX: [31:0] data  [63:32] hdr  [95:64] cks
    //   RX: [31:0] data  [32] 0 (was err)  [64:33] hdr  [96:65] cks  [97] sof
    assign phy_tx_data       = s_qlink_tx.tdata[31:0];
    assign phy_tx_hdr        = s_qlink_tx.tdata[63:32];
    assign phy_tx_cks        = s_qlink_tx.tdata[95:64];
    assign phy_tx_valid      = s_qlink_tx.tvalid;
    assign phy_tx_last       = s_qlink_tx.tlast;
    assign s_qlink_tx.tready = phy_tx_ready;

    assign m_qlink_rx.tdata  = {158'b0, phy_rx_sof, phy_rx_cks,
                                phy_rx_hdr, 1'b0, phy_rx_data};
    assign m_qlink_rx.tvalid = phy_rx_valid;
    // NOT AXI4-Stream semantics: tlast is an independent end-of-frame strobe on
    // a cycle where tvalid is low (holding a word back to align them would cost
    // a cycle per frame). qlink_phy_shim splits the pair straight back apart.
    assign m_qlink_rx.tlast  = phy_rx_eof;
    assign m_qlink_rx.tkeep  = '1;
    // tready is ignored: stalling a real-time syndrome stream cannot un-miss a
    // deadline. Lost frames show up as CRC errors or missed rounds.

endmodule
