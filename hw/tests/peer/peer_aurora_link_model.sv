`timescale 1ns / 1ps

// Behavioral model of two Aurora 64B/66B framing cores (four lanes, 256-bit
// user interface, Immediate NFC, CRC) joined by a cable, for device-free
// tests of the peer transport. It models what the transport relies on:
//
//   * channel_up on both ends once both cores are out of reset for
//     LINK_UP_NS, and on neither end while either core is reset, the cable
//     is cut, or a hard error occurred;
//   * transfers delivered in order after WIRE_NS, push-only on receive;
//     transfers in flight are lost when the channel drops;
//   * immediate NFC: a nonzero command pauses the remote transmitter
//     between transfers until a zero command arrives, after WIRE_NS;
//   * a per-frame CRC verdict CRC_LATENCY receive cycles after the final
//     transfer; frames can be corrupted on request;
//   * periodic clock-compensation gaps on transmit.
//
// The data vectors use the transport's byte order (byte b at bits 8b+7:8b).
module peer_aurora_link_model #(
    parameter real WIRE_NS = 60.0,
    parameter real LINK_UP_NS = 400.0,
    parameter int CRC_LATENCY = 1,
    parameter int CC_INTERVAL = 1000
) (
    // Side A
    input  logic         a_user_clk,
    input  logic         a_pma_init,
    input  logic         a_reset_pb,
    input  logic [255:0] a_tx_tdata,
    input  logic [31:0]  a_tx_tkeep,
    input  logic         a_tx_tlast,
    input  logic         a_tx_tvalid,
    output logic         a_tx_tready,
    output logic [255:0] a_rx_tdata,
    output logic [31:0]  a_rx_tkeep,
    output logic         a_rx_tlast,
    output logic         a_rx_tvalid,
    input  logic [15:0]  a_nfc_tdata,
    input  logic         a_nfc_tvalid,
    output logic         a_nfc_tready,
    output logic         a_channel_up,
    output logic         a_hard_err,
    output logic         a_soft_err,
    output logic         a_crc_valid,
    output logic         a_crc_pass,
    // Side B
    input  logic         b_user_clk,
    input  logic         b_pma_init,
    input  logic         b_reset_pb,
    input  logic [255:0] b_tx_tdata,
    input  logic [31:0]  b_tx_tkeep,
    input  logic         b_tx_tlast,
    input  logic         b_tx_tvalid,
    output logic         b_tx_tready,
    output logic [255:0] b_rx_tdata,
    output logic [31:0]  b_rx_tkeep,
    output logic         b_rx_tlast,
    output logic         b_rx_tvalid,
    input  logic [15:0]  b_nfc_tdata,
    input  logic         b_nfc_tvalid,
    output logic         b_nfc_tready,
    output logic         b_channel_up,
    output logic         b_hard_err,
    output logic         b_soft_err,
    output logic         b_crc_valid,
    output logic         b_crc_pass,
    // Fault injection
    input  logic         cable_cut,
    input  logic         corrupt_a_to_b,   // corrupt the next frame A sends
    input  logic         corrupt_b_to_a,
    input  logic         hard_err_a,       // pulse: hard error at A
    input  logic         soft_err_b        // pulse: soft error at B
);
    typedef struct {
        logic [255:0] data;
        logic [31:0]  keep;
        logic         last;
        logic         corrupt;
        real          arrive;
    } transfer_t;

    typedef struct {
        logic [15:0] command;
        real         arrive;
    } nfc_t;

    transfer_t ab_q[$], ba_q[$];
    nfc_t ab_nfc_q[$], ba_nfc_q[$];

    // Channel state.
    logic hard_fault;
    real ready_since;
    logic channel;
    logic both_ready;

    assign both_ready = !a_pma_init && !a_reset_pb && !b_pma_init && !b_reset_pb &&
                        !cable_cut && !hard_fault;

    initial begin
        channel = 1'b0;
        hard_fault = 1'b0;
        ready_since = -1.0;
    end

    always @(posedge a_user_clk or posedge b_user_clk) begin
        if (!both_ready) begin
            if (channel) begin
                ab_q.delete();
                ba_q.delete();
                ab_nfc_q.delete();
                ba_nfc_q.delete();
            end
            channel <= 1'b0;
            ready_since = -1.0;
        end else begin
            if (ready_since < 0.0)
                ready_since = $realtime;
            if (!channel && $realtime - ready_since >= LINK_UP_NS)
                channel <= 1'b1;
        end
    end

    // A hard error drops the channel until the core is reset.
    always @(posedge a_user_clk) begin
        if (a_reset_pb || a_pma_init)
            hard_fault <= 1'b0;
        else if (hard_err_a && channel)
            hard_fault <= 1'b1;
    end
    assign a_hard_err = hard_err_a && channel;
    assign b_hard_err = 1'b0;
    assign a_soft_err = 1'b0;
    assign b_soft_err = soft_err_b && channel;

    assign a_channel_up = channel;
    assign b_channel_up = channel;

    // ------------------------------------------------------------------
    // Direction A -> B
    // ------------------------------------------------------------------
    logic a_paused;
    int a_cc_count;
    logic a_corrupt_frame;
    logic a_corrupt_pending;
    logic a_frame_open;
    initial begin
        a_paused = 1'b0;
        a_cc_count = 0;
        a_corrupt_frame = 1'b0;
        a_corrupt_pending = 1'b0;
        a_frame_open = 1'b0;
    end
    assign a_tx_tready = channel && !a_paused && (a_cc_count != 0);
    always @(posedge a_user_clk) begin
        a_cc_count <= (a_cc_count == CC_INTERVAL - 1) ? 0 : a_cc_count + 1;
        if (corrupt_a_to_b)
            a_corrupt_pending = 1'b1;
        if (a_tx_tvalid && a_tx_tready) begin
            transfer_t t;
            if (!a_frame_open && a_corrupt_pending) begin
                a_corrupt_frame = 1'b1;
                a_corrupt_pending = 1'b0;
            end
            t.data = a_tx_tdata;
            t.keep = a_tx_tkeep;
            t.last = a_tx_tlast;
            t.corrupt = a_corrupt_frame;
            t.arrive = $realtime + WIRE_NS;
            if (t.corrupt)
                t.data[7:0] = t.data[7:0] ^ 8'h5a;
            ab_q.push_back(t);
            a_frame_open <= !a_tx_tlast;
            if (a_tx_tlast)
                a_corrupt_frame = 1'b0;
        end
        if (!channel) begin
            a_paused <= 1'b0;
            a_frame_open <= 1'b0;
        end else if (ba_nfc_q.size() != 0 && ba_nfc_q[0].arrive <= $realtime) begin
            a_paused <= ba_nfc_q[0].command != 16'h0000;
            void'(ba_nfc_q.pop_front());
        end
    end

    // B receive
    logic [CRC_LATENCY:0] b_crc_pipe_valid;
    logic [CRC_LATENCY:0] b_crc_pipe_pass;
    initial begin
        b_crc_pipe_valid = '0;
        b_crc_pipe_pass = '0;
        b_rx_tvalid = 1'b0;
    end
    always @(posedge b_user_clk) begin
        b_rx_tvalid <= 1'b0;
        b_crc_pipe_valid <= {b_crc_pipe_valid[CRC_LATENCY-1:0], 1'b0};
        b_crc_pipe_pass <= {b_crc_pipe_pass[CRC_LATENCY-1:0], 1'b0};
        if (channel && ab_q.size() != 0 && ab_q[0].arrive <= $realtime) begin
            transfer_t t;
            t = ab_q.pop_front();
            b_rx_tvalid <= 1'b1;
            b_rx_tdata <= t.data;
            b_rx_tkeep <= t.keep;
            b_rx_tlast <= t.last;
            if (t.last) begin
                b_crc_pipe_valid[0] <= 1'b1;
                b_crc_pipe_pass[0] <= !t.corrupt;
            end
        end
    end
    assign b_crc_valid = b_crc_pipe_valid[CRC_LATENCY];
    assign b_crc_pass = b_crc_pipe_pass[CRC_LATENCY];

    // B NFC to A
    assign b_nfc_tready = channel;
    always @(posedge b_user_clk) begin
        if (channel && b_nfc_tvalid) begin
            nfc_t n;
            n.command = b_nfc_tdata;
            n.arrive = $realtime + WIRE_NS;
            ba_nfc_q.push_back(n);
        end
    end

    // ------------------------------------------------------------------
    // Direction B -> A
    // ------------------------------------------------------------------
    logic b_paused;
    int b_cc_count;
    logic b_corrupt_frame;
    logic b_corrupt_pending;
    logic b_frame_open;
    initial begin
        b_paused = 1'b0;
        b_cc_count = 0;
        b_corrupt_frame = 1'b0;
        b_corrupt_pending = 1'b0;
        b_frame_open = 1'b0;
    end
    assign b_tx_tready = channel && !b_paused && (b_cc_count != 0);
    always @(posedge b_user_clk) begin
        b_cc_count <= (b_cc_count == CC_INTERVAL - 1) ? 0 : b_cc_count + 1;
        if (corrupt_b_to_a)
            b_corrupt_pending = 1'b1;
        if (b_tx_tvalid && b_tx_tready) begin
            transfer_t t;
            if (!b_frame_open && b_corrupt_pending) begin
                b_corrupt_frame = 1'b1;
                b_corrupt_pending = 1'b0;
            end
            t.data = b_tx_tdata;
            t.keep = b_tx_tkeep;
            t.last = b_tx_tlast;
            t.corrupt = b_corrupt_frame;
            t.arrive = $realtime + WIRE_NS;
            if (t.corrupt)
                t.data[7:0] = t.data[7:0] ^ 8'h5a;
            ba_q.push_back(t);
            b_frame_open <= !b_tx_tlast;
            if (b_tx_tlast)
                b_corrupt_frame = 1'b0;
        end
        if (!channel) begin
            b_paused <= 1'b0;
            b_frame_open <= 1'b0;
        end else if (ab_nfc_q.size() != 0 && ab_nfc_q[0].arrive <= $realtime) begin
            b_paused <= ab_nfc_q[0].command != 16'h0000;
            void'(ab_nfc_q.pop_front());
        end
    end

    logic [CRC_LATENCY:0] a_crc_pipe_valid;
    logic [CRC_LATENCY:0] a_crc_pipe_pass;
    initial begin
        a_crc_pipe_valid = '0;
        a_crc_pipe_pass = '0;
        a_rx_tvalid = 1'b0;
    end
    always @(posedge a_user_clk) begin
        a_rx_tvalid <= 1'b0;
        a_crc_pipe_valid <= {a_crc_pipe_valid[CRC_LATENCY-1:0], 1'b0};
        a_crc_pipe_pass <= {a_crc_pipe_pass[CRC_LATENCY-1:0], 1'b0};
        if (channel && ba_q.size() != 0 && ba_q[0].arrive <= $realtime) begin
            transfer_t t;
            t = ba_q.pop_front();
            a_rx_tvalid <= 1'b1;
            a_rx_tdata <= t.data;
            a_rx_tkeep <= t.keep;
            a_rx_tlast <= t.last;
            if (t.last) begin
                a_crc_pipe_valid[0] <= 1'b1;
                a_crc_pipe_pass[0] <= !t.corrupt;
            end
        end
    end
    assign a_crc_valid = a_crc_pipe_valid[CRC_LATENCY];
    assign a_crc_pass = a_crc_pipe_pass[CRC_LATENCY];

    assign a_nfc_tready = channel;
    always @(posedge a_user_clk) begin
        if (channel && a_nfc_tvalid) begin
            nfc_t n;
            n.command = a_nfc_tdata;
            n.arrive = $realtime + WIRE_NS;
            ab_nfc_q.push_back(n);
        end
    end

    initial begin
        if (CRC_LATENCY < 1)
            $fatal(1, "link model CRC_LATENCY must be at least 1");
    end
endmodule
