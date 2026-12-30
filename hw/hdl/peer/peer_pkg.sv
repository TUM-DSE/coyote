`timescale 1ns / 1ps

// Generic Coyote peer-link contract shared by transports and their owner.
//
// A peer link carries tlast-delimited frames of 512-bit beats. The receive
// side delivers only complete frames that the transport accepted as intact;
// a frame that is truncated by a link loss, fails the transport integrity
// check or exceeds the receive bound is never delivered. Every such loss
// ends the current epoch, so a consumer either sees every frame of an epoch
// in order or sees the link leave the operational state.
//
// Within an epoch the transmit side sends accepted frames in order. Beats
// offered while the link is not operational are accepted and discarded, and
// the remainder of a frame that was open when an epoch ended is discarded,
// so every epoch starts on a frame boundary on the wire.
package coyote_peer_pkg;

    // Version of this package's status/control layout and of the stream
    // semantics above.
    localparam integer PEER_INTERFACE_VERSION = 2;

    // Fault reasons. A reason bit is latched while it is observed; the set
    // that ended an epoch is published as last_fault when the link leaves the
    // operational state.
    localparam integer PEER_FAULT_CHANNEL_DOWN      = 0;  // transport channel lost
    localparam integer PEER_FAULT_HARD_ERROR        = 1;  // transport hard error
    localparam integer PEER_FAULT_INTEGRITY         = 2;  // frame integrity check failed
    localparam integer PEER_FAULT_RX_OVERFLOW       = 3;  // receive data refused after flow control
    localparam integer PEER_FAULT_OVERSIZE_FRAME    = 4;  // frame exceeded the receive bound
    localparam integer PEER_FAULT_INTEGRITY_MISSING = 5;  // no integrity verdict for a frame
    localparam integer PEER_FAULT_PHY_NOT_READY     = 6;  // transceiver/clock health lost
    localparam integer PEER_FAULT_RESET_REQUEST     = 7;  // owner requested a link reset
    localparam integer PEER_FAULT_BITS              = 16;

    typedef struct packed {
        logic                       link_up;        // operational, frames flow
        logic [3:0]                 lane_up;
        logic                       channel_up;     // transport channel (raw)
        logic [31:0]                epoch;          // increments when the link becomes operational
        logic [PEER_FAULT_BITS-1:0] fault;          // reasons seen since the current epoch started
        logic [PEER_FAULT_BITS-1:0] last_fault;     // reasons that ended the previous epoch
        logic [31:0]                epochs_ended;
        logic [63:0]                rx_frames;      // frames delivered
        logic [63:0]                rx_beats;
        logic [31:0]                rx_dropped_frames;  // frames not delivered (truncated, bad, oversize, epoch end)
        logic [63:0]                tx_frames;      // frames sent to the transport
        logic [63:0]                tx_beats;
        logic [31:0]                tx_discarded_beats; // beats discarded while not operational
        logic [31:0]                integrity_errors;
        logic [31:0]                soft_errors;
        logic [31:0]                hard_errors;
        logic [31:0]                pause_requests;     // flow-control pause commands sent
        logic [63:0]                pause_cycles;       // cycles the receive buffer requested a pause
        logic [15:0]                rx_buffer_high_water; // beats
        logic [15:0]                rx_buffer_capacity;   // beats
    } peer_link_status_t;

    typedef struct packed {
        // Level: while high the link is held in reset; a rising edge ends the
        // current epoch with PEER_FAULT_RESET_REQUEST.
        logic       reset_request;
        // Clear the sticky fault set and the high-water mark.
        logic       clear_faults;
        // Transceiver loopback request (transport specific; 0 = normal).
        logic [2:0] loopback;
    } peer_link_control_t;

endpackage
