/**
 * QLINK framer, RAW-mode GT.
 *
 * The GT does no line coding or gearboxing, so the three jobs its PCS used to
 * do live here:
 *   WORD ALIGNMENT   pulse rxslide until the received word matches W_ALIGN
 *   DC BALANCE       scramble everything except ALIGN (x^58 + x^39 + 1,
 *                    self-synchronous; qlink_scrambler.sv is the reference model)
 *   FRAMING          ALIGN when idle; a frame is the first non-ALIGN word
 *
 * Wire protocol:
 *   idle    ALIGN ALIGN ALIGN ...                 unscrambled
 *   frame   HDR PAY x PAYLOAD_WORDS TRAILER       scrambled
 * Frame length is fixed, so a payload word that scrambles to ALIGN is just
 * payload. Only HDR scrambling to ALIGN loses a frame (2^-32 per frame), and
 * the receiver's round tracking counts it as a miss.
 *
 * TX runs on the local transmit clock, RX on the recovered clock; they share
 * no state.
 */
module qlink_framer_raw #(
    parameter logic [31:0] W_ALIGN = 32'h5C3D_2A96,
    // rxslide must be held low for at least 32 RXUSRCLK cycles between pulses
    // (UG578).
    parameter int SLIDE_WAIT = 64,
    // Consecutive ALIGN words needed to declare alignment good.
    parameter int LOCK_COUNT = 32,
    // Consecutive words with no ALIGN before alignment is re-hunted. Must exceed
    // the longest legitimate gapless frame burst; 16384 words (~42 us) is about
    // 2700 back-to-back frames. Lower it in simulation to keep tests short.
    parameter int LOSS_COUNT = 16384,
    // Frame = HDR + PAYLOAD_WORDS + TRAILER (64 B at 14).
    parameter int PAYLOAD_WORDS = 14
) (
    // ---- TX domain ----
    input  logic          clk_tx,
    input  logic          rstn_tx,
    input  logic          link_up_tx,
    input  logic [31:0]   phy_tx_data,
    input  logic          phy_tx_valid,
    input  logic          phy_tx_last,
    output logic          phy_tx_ready,
    // HDR and CRC trailer take their own wire slots, not payload words.
    input  logic [31:0]   phy_tx_hdr,
    input  logic [31:0]   phy_tx_cks,
    output logic [31:0]   gt_txdata,

    // ---- RX domain ----
    input  logic          clk_rx,
    input  logic          rstn_rx,
    input  logic          link_up_rx,
    output logic [31:0]   phy_rx_data,
    output logic          phy_rx_valid,
    output logic          phy_rx_eof,
    output logic          phy_rx_err,   // always 0: raw mode has no per-word error
    output logic [31:0]   phy_rx_hdr,
    output logic          phy_rx_sof,
    output logic [31:0]   phy_rx_cks,
    input  logic [31:0]   gt_rxdata,
    output logic          rxslide,
    output logic          rx_aligned,
    // Idle is a known pattern, so every bit error during idle is countable.
    output logic [15:0]   ber_count,
    output logic [1:0]    dbg           // {rx_aligned, ber_count != 0}
);

    // Self-synchronous scrambler, unrolled for a 32-bit word. The feedback taps
    // (57, 38) are never among the 32 bits a word shifts in, so bit i of the
    // output is in[i] ^ s[57-i] ^ s[38-i] for the CURRENT state, and the next
    // state is the old low 26 bits followed by the ciphertext, bit 0 first.
    function automatic logic [31:0] scramble(input logic [31:0] d, input logic [57:0] s);
        for (int i = 0; i < 32; i++) scramble[i] = d[i] ^ s[57-i] ^ s[38-i];
    endfunction

    function automatic logic [57:0] next_state(input logic [57:0] s, input logic [31:0] cipher);
        next_state[57:32] = s[25:0];
        for (int i = 0; i < 32; i++) next_state[31-i] = cipher[i];
    endfunction

    // ================================================================ TX
    // Only the FSM state is registered: the header is emitted combinationally
    // on the cycle phy_tx_valid is first seen, and so is the trailer. A
    // registered header stage costs a cycle of latency per frame.
    typedef enum logic [1:0] { T_IDLE, T_DATA, T_EOF } tx_e;
    tx_e tx_state;

    logic [57:0] scr_state;
    logic [31:0] scr_in, tx_word_fast;

    always_comb begin
        case (tx_state)
            T_IDLE:  scr_in = phy_tx_hdr;
            T_DATA:  scr_in = phy_tx_data;
            T_EOF:   scr_in = phy_tx_cks;
            default: scr_in = 32'h0;
        endcase
    end

    // One process for the whole XOR so the word settles in a single simulation
    // delta when scr_state changes (the trailer case); see rx_word_fast.
    always_comb tx_word_fast = scramble(scr_in, scr_state);

    // ALIGN goes out unscrambled: a receiver that has not locked cannot
    // descramble.
    always_comb begin
        if (tx_state == T_IDLE)
            gt_txdata = (rstn_tx && link_up_tx && phy_tx_valid) ? tx_word_fast : W_ALIGN;
        else
            gt_txdata = tx_word_fast;
    end

    always_ff @(posedge clk_tx) begin
        if (!rstn_tx) begin
            tx_state  <= T_IDLE;
            scr_state <= '1;
        end else begin
            // Idle forces the state to '1 every cycle (RX does the same), so
            // every frame starts from a state both ends agree on, with no
            // handshake: at cold start, after re-lock, after any prior frame.
            if (tx_state == T_IDLE && !(link_up_tx && phy_tx_valid))
                scr_state <= '1;
            else
                scr_state <= next_state(scr_state, tx_word_fast);

            case (tx_state)
                T_IDLE: if (link_up_tx && phy_tx_valid) tx_state <= T_DATA;
                T_DATA: if (phy_tx_valid && phy_tx_last) tx_state <= T_EOF;
                T_EOF:  tx_state <= T_IDLE;
                default: tx_state <= T_IDLE;
            endcase
        end
    end

    assign phy_tx_ready = (tx_state == T_DATA);

    // synthesis translate_off
    // qlink_link_tx holds phy_tx_valid for the whole frame. A bubble has no
    // matching skip on RX, so the scramblers would diverge permanently.
    always_ff @(posedge clk_tx)
        if (rstn_tx && tx_state == T_DATA && !phy_tx_valid)
            $error("qlink_framer_raw: mid-frame bubble on phy_tx_valid; scramblers will diverge.");
    // synthesis translate_on

    // ================================================================ RX
    // Declared before the alignment FSM that reads rx_state: an undeclared
    // identifier becomes an implicit 1-bit wire that reads 0 and synthesises
    // cleanly.
    typedef enum logic [1:0] { R_IDLE, R_PAY, R_TRAIL } rx_e;
    rx_e        rx_state;
    logic [7:0] rx_left;
    logic [57:0] des_state;

    wire rx_is_align = (gt_rxdata == W_ALIGN);

    // The RX outputs are combinational from gt_rxdata and registered state; a
    // registered output stage costs a cycle of latency. The descrambled word
    // is computed in one process straight from des_state so it settles in the
    // same simulation delta as rx_state-derived strobes. qlink_link_rx relies
    // on sof and eof both being zero-hop: back-to-back frames put one frame's
    // eof right before the next sof, and a late eof would collide with it.
    logic [31:0] rx_word_fast;
    always_comb rx_word_fast = scramble(gt_rxdata, des_state);

    assign phy_rx_data  = rx_word_fast;
    assign phy_rx_hdr   = rx_word_fast;
    assign phy_rx_cks   = rx_word_fast;
    assign phy_rx_valid = rstn_rx && link_up_rx && rx_aligned && (rx_state == R_PAY);
    assign phy_rx_sof   = rstn_rx && link_up_rx && rx_aligned && (rx_state == R_IDLE) && !rx_is_align;
    assign phy_rx_eof   = rstn_rx && link_up_rx && rx_aligned && (rx_state == R_TRAIL);
    assign phy_rx_err   = 1'b0;

    // A non-ALIGN word while idle looks like a frame start until the next word
    // arrives. This flag defers the call a cycle: idle -> non-ALIGN -> ALIGN is
    // a one-word glitch, while a real frame moves to R_PAY and never confirms it.
    logic idle_glitch_pending;

    // ---- alignment FSM: pulse rxslide until ALIGN appears ----
    typedef enum logic [1:0] { A_HUNT, A_WAIT, A_LOCKED } al_e;
    al_e         al_state;
    logic [7:0]  al_wait;
    logic [7:0]  al_good;
    logic [15:0] al_lost;

    always_ff @(posedge clk_rx) begin
        if (!rstn_rx) begin
            al_state   <= A_HUNT;
            al_wait    <= '0;
            al_good    <= '0;
            al_lost    <= '0;
            rxslide    <= 1'b0;
            rx_aligned <= 1'b0;
        end else begin
            rxslide <= 1'b0;
            case (al_state)
                A_HUNT: begin
                    if (rx_is_align) begin
                        if (al_good == LOCK_COUNT[7:0]) begin
                            al_state   <= A_LOCKED;
                            rx_aligned <= 1'b1;
                            al_lost    <= '0;
                        end else begin
                            al_good <= al_good + 8'd1;
                        end
                    end else begin
                        al_good  <= '0;
                        rxslide  <= 1'b1;
                        al_wait  <= SLIDE_WAIT[7:0];
                        al_state <= A_WAIT;
                    end
                end
                A_WAIT: begin
                    // RXSLIDE needs a pulse of at least TWO RXUSRCLK2 cycles
                    // (UG578 v1.3 revision history; its attribute table still
                    // says one, which is the stale copy). A one-cycle pulse is
                    // silently ignored and the aligner hunts forever, which looks
                    // exactly like a dead cable. A_HUNT drove cycle 1; this is 2.
                    if (al_wait == SLIDE_WAIT[7:0]) rxslide <= 1'b1;

                    if (al_wait == 8'd0) al_state <= A_HUNT;
                    else                 al_wait  <= al_wait - 8'd1;
                end
                A_LOCKED: begin
                    // Loss of alignment must trip on the ABSENCE of ALIGN. When
                    // word alignment is lost every word is a rotation of W_ALIGN
                    // and no rotation equals it (tb_qlink_align), so a detector
                    // gated on seeing ALIGN is blind to the fault. Do not qualify
                    // on rx_state either: misaligned garbage drags the receiver
                    // into R_PAY and would slow detection by ~1000x.
                    if (rx_is_align) begin
                        al_lost <= '0;
                    end else if (al_lost == LOSS_COUNT[15:0]) begin
                        al_state   <= A_HUNT;
                        rx_aligned <= 1'b0;
                        al_good    <= '0;
                        al_lost    <= '0;
                    end else begin
                        al_lost <= al_lost + 16'd1;
                    end
                end
            endcase
        end
    end

    // ---- frame reception ----
    always_ff @(posedge clk_rx) begin
        if (!rstn_rx) begin
            rx_state            <= R_IDLE;
            des_state           <= '1;
            rx_left             <= '0;
            ber_count           <= '0;
            idle_glitch_pending <= 1'b0;
        end else begin
            // Forced to '1 on every real idle word, mirroring TX; this also
            // clears drift picked up while the aligner was hunting. Inside a
            // frame every word advances the state even if it happens to equal
            // W_ALIGN: TX scrambled and sent it, so skipping it here would
            // desynchronise the two ends permanently.
            if (rx_state == R_IDLE && rx_is_align)
                des_state <= '1;
            else
                des_state <= next_state(des_state, gt_rxdata);

            idle_glitch_pending <= rx_aligned && (rx_state == R_IDLE) && !rx_is_align;

            if (!link_up_rx || !rx_aligned) begin
                rx_state <= R_IDLE;
            end else begin
                case (rx_state)
                    R_IDLE: begin
                        if (!rx_is_align) begin
                            rx_left  <= PAYLOAD_WORDS[7:0];
                            rx_state <= R_PAY;
                        end
                    end
                    R_PAY: begin
                        rx_left <= rx_left - 8'd1;
                        if (rx_left == 8'd1) rx_state <= R_TRAIL;
                    end
                    R_TRAIL: rx_state <= R_IDLE;
                    default: rx_state <= R_IDLE;
                endcase
            end

            // Count only confirmed one-word idle glitches; the raw "non-ALIGN
            // while idle" condition is also every frame start.
            if (idle_glitch_pending && rx_is_align && ber_count != 16'hFFFF)
                ber_count <= ber_count + 16'd1;
        end
    end

    assign dbg = {rx_aligned, (ber_count != 16'd0)};

endmodule
