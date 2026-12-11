/**
 * Behavioral LVDS link model (hw/hdl/qlink/tree/).
 *
 * Models the CONTRACT of the controller<->hub LVDS link, not its 3-pair,
 * 4-bit-beat serialization: a record of `tx_bytes` content bytes is delivered
 * `INTERCEPT_BEATS + ceil(bytes*8/12)` beats after `tx_start`, carrying
 * only the first `tx_bytes` bytes of `tx_data` (the rest arrives as 0), and
 * only if the receive window is open at the delivery beat. A turnaround tail
 * of `TAIL_BEATS` holds the link busy afterwards; a launch while busy is lost
 * and counted (c_collide) -- the timetable must never cause one.
 * One clk edge = one 3.2 ns beat.
 *
 * The timing constants are the spec's bench numbers (16 ns intercept = 5 beats;
 * 9.6 ns tail = 3 beats); when hardware measures them (thread 1), override the
 * parameters -- the tree logic above is unaffected. Portable: plain logic.
 */
`timescale 1ns/1ps
module qlink_phy_lvds import qlink_tree_pkg::*; #(
    parameter int INTERCEPT_BEATS = 5,   // 16 ns one-way intercept
    parameter int TAIL_BEATS      = 3    // 9.6 ns turnaround
)(
    input  logic         clk,
    input  logic         rstn,

    input  logic         tx_start,       // 1-beat pulse: launch this record
    input  logic [15:0]  tx_bytes,       // content bytes (drives beat count)
    input  logic [511:0] tx_data,        // carried opaque

    input  logic         rx_win_open,    // far-end receive gate, sampled at delivery

    output logic         rx_valid,       // 1-beat pulse on delivery
    output logic [511:0] rx_data,
    output logic [15:0]  rx_bytes,
    output logic         busy,           // high from accept through the tail
    output logic [31:0]  c_dropped,      // deliveries suppressed by a closed window
    output logic [31:0]  c_collide       // launches lost because the link was busy
);
    typedef enum logic [1:0] { IDLE, XFER, TAIL } state_t;
    state_t       st;
    logic [15:0]  cnt, tail_cnt;
    logic         last;              // registered: this XFER cycle is the delivery beat
    logic [511:0] hold_data, mask;
    logic [15:0]  hold_bytes;

    wire [6:0]  nb64   = (tx_bytes > 16'd64) ? 7'd64 : tx_bytes[6:0];   // a record is <= 64 B
    wire [15:0] nm1    = 16'(INTERCEPT_BEATS + lvds_beats(int'(nb64))) - 16'd1;
    wire        deliver = st == XFER && last;

    // Control. The accept edge is the first of the nbeats edges, so rx_valid
    // lands exactly nbeats edges after tx_start (cnt counts the rest).
    always_ff @(posedge clk) begin
        if (!rstn) begin
            st <= IDLE; cnt <= '0; tail_cnt <= '0; last <= 1'b0;
            rx_valid <= 1'b0; c_dropped <= '0; c_collide <= '0;
        end else begin
            rx_valid <= deliver && rx_win_open;
            if (tx_start && st != IDLE) c_collide <= c_collide + 32'd1;
            if (deliver && !rx_win_open) c_dropped <= c_dropped + 32'd1;
            case (st)
                IDLE: if (tx_start) begin
                    cnt  <= nm1;
                    last <= nm1 <= 16'd1;
                    st   <= XFER;
                end
                XFER: if (!last) begin
                    cnt  <= cnt - 16'd1;
                    last <= cnt <= 16'd2;
                end else begin
                    last     <= 1'b0;
                    tail_cnt <= 16'(TAIL_BEATS);
                    st       <= (TAIL_BEATS == 0) ? IDLE : TAIL;
                end
                TAIL: if (tail_cnt > 16'd1) tail_cnt <= tail_cnt - 16'd1;
                      else                  st <= IDLE;
                default: st <= IDLE;
            endcase
        end
    end

    // Data (no reset). While idle the input is sampled every cycle, so the
    // record of the accept cycle is held without tx_start in the enable; the
    // byte mask is formed from the held length during the transfer and applied
    // on delivery (only the first hold_bytes bytes arrive).
    always_ff @(posedge clk) begin
        if (st == IDLE) begin hold_data <= tx_data; hold_bytes <= tx_bytes; end
        mask <= byte_mask(hold_bytes);
        if (deliver) begin rx_data <= hold_data & mask; rx_bytes <= hold_bytes; end
    end

    assign busy = (st != IDLE);
endmodule
