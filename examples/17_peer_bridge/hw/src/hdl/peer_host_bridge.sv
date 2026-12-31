`timescale 1ns / 1ps

import lynxTypes::*;
import coyote_peer_pkg::*;

`include "axi_macros.svh"

// Resident service that bridges the host stream of region 0 to the peer link.
//
//   host stream (region 0) -> peer link : every host packet is one frame
//   peer link -> host stream (region 0) : every frame is one host packet
//
// The frames are not modified. A host packet is held on the FPGA until its
// last beat has arrived and only then sent, one beat per cycle, so the host's
// DMA rate does not pace the frame on the link. A free-running aclk cycle
// counter timestamps the first beat of every transmitted frame (the start of
// the send) and the first and last beat of every received frame into two
// logs, so the host can measure the peer's round trip on one clock without
// PCIe on the measured path. A host packet longer than TX_MAX_FRAME_BEATS is
// not sent and is counted. The application regions receive nothing.
//
// Control registers (64-bit, service window offsets):
//   0x000  identity: [63:32] "PBRG", [31:16] layout version, [15:0] log depth
//   0x008  link: [0] link_up, [4:1] lane_up, [5] channel_up,
//          [31:16] fault, [47:32] last_fault
//   0x010  [31:0] epoch, [63:32] epochs ended
//   0x018  receive frames          0x020  receive beats
//   0x028  [31:0] receive frames dropped, [63:32] transmit beats discarded
//   0x030  transmit frames         0x038  transmit beats
//   0x040  [31:0] integrity errors, [63:32] soft errors
//   0x048  [31:0] hard errors, [63:32] pause requests
//   0x050  pause cycles
//   0x058  [15:0] receive buffer high water, [31:16] capacity (beats)
//   0x060  cycle counter
//   0x068  transmit log count (frames logged since clear)
//   0x070  receive log count
//   0x078  log read index (write), last written index (read)
//   0x080  control (read/write): [0] link reset request, [1] clear faults,
//          [4:2] loopback, [8] clear logs (self-clearing)
//   0x088  transmit log entry at the read index: first-beat cycle
//   0x090  receive log entry at the read index: first-beat cycle
//   0x098  receive log entry at the read index: last-beat cycle
//   0x0a0  control reads received (AXI4-Lite read transactions)
//   0x0a8  control writes received (AXI4-Lite write transactions)
//   0x0b0  transmit hold: [31:0] host packets dropped as too long,
//          [47:32] longest frame in beats, [63:48] beats held now
//
// Unused offsets read as zero and ignore writes, and every write applies only
// its strobed bytes. The host may reach the window through a wider bus that
// accesses the neighbouring words of a register as well; a decode error on a
// neighbour would then fail the host's access to the register itself.
module peer_host_bridge #(
    parameter int LOG_DEPTH = 4096,
    // Transmit hold buffer (beats) and the longest frame it holds; the far
    // end's receive commit buffer limits a frame to 128 beats.
    parameter int TX_HOLD_DEPTH = 256,
    parameter int TX_MAX_FRAME_BEATS = 128
) (
    AXI4L.s     s_axi_ctrl,
    AXI4S.s     s_axis_host_in  [N_REGIONS],
    AXI4S.m     m_axis_host_in  [N_REGIONS],
    AXI4S.s     s_axis_host_out [N_REGIONS],
    AXI4S.m     m_axis_host_out [N_REGIONS],
    AXI4S.s     s_axis_peer_recv [N_PEER_LINKS],
    AXI4S.m     m_axis_peer_send [N_PEER_LINKS],
    input  peer_link_status_t  [N_PEER_LINKS-1:0] peer_status,
    output peer_link_control_t [N_PEER_LINKS-1:0] peer_control,
    input logic aclk,
    input logic aresetn
);
    localparam int LOG_W = $clog2(LOG_DEPTH);

    // Host -> peer: store and forward. A frame becomes visible to the link
    // only after its last beat was written, then streams one beat per cycle.
    logic tx_hold_oversize;
    logic [$clog2(TX_HOLD_DEPTH+1)-1:0] tx_hold_occupancy;
    peer_frame_commit_buffer #(
        .DATA_W(AXI_DATA_BITS),
        .DEPTH(TX_HOLD_DEPTH),
        .MAX_FRAME_BEATS(TX_MAX_FRAME_BEATS)
    ) inst_to_peer (
        .aclk(aclk), .aresetn(aresetn), .flush(1'b0),
        .s_tdata(s_axis_host_in[0].tdata), .s_tkeep(s_axis_host_in[0].tkeep),
        .s_tlast(s_axis_host_in[0].tlast), .s_tbad(1'b0), .s_tvalid(s_axis_host_in[0].tvalid),
        .s_tready(s_axis_host_in[0].tready),
        .m_tdata(m_axis_peer_send[0].tdata), .m_tkeep(m_axis_peer_send[0].tkeep),
        .m_tlast(m_axis_peer_send[0].tlast), .m_tvalid(m_axis_peer_send[0].tvalid),
        .m_tready(m_axis_peer_send[0].tready),
        .frame_committed(), .frame_dropped(), .frame_oversize(tx_hold_oversize),
        .flushed_frames(), .flush_done(), .occupancy(tx_hold_occupancy));

    // Peer -> host through a registered queue.

    peer_axis_skid_buffer inst_to_host (
        .aclk(aclk), .aresetn(aresetn),
        .s_tdata(s_axis_peer_recv[0].tdata), .s_tkeep(s_axis_peer_recv[0].tkeep),
        .s_tlast(s_axis_peer_recv[0].tlast), .s_tvalid(s_axis_peer_recv[0].tvalid),
        .s_tready(s_axis_peer_recv[0].tready),
        .m_tdata(m_axis_host_out[0].tdata), .m_tkeep(m_axis_host_out[0].tkeep),
        .m_tlast(m_axis_host_out[0].tlast), .m_tvalid(m_axis_host_out[0].tvalid),
        .m_tready(m_axis_host_out[0].tready));

    // Application regions are idle.
    for (genvar region = 0; region < N_REGIONS; region++) begin : g_regions
        assign m_axis_host_in[region].tdata = '0;
        assign m_axis_host_in[region].tkeep = '0;
        assign m_axis_host_in[region].tlast = 1'b0;
        assign m_axis_host_in[region].tvalid = 1'b0;
        assign s_axis_host_out[region].tready = 1'b1;
        if (region != 0) begin : g_other_host
            assign s_axis_host_in[region].tready = 1'b1;
            assign m_axis_host_out[region].tdata = '0;
            assign m_axis_host_out[region].tkeep = '0;
            assign m_axis_host_out[region].tlast = 1'b0;
            assign m_axis_host_out[region].tvalid = 1'b0;
        end
    end

    // ------------------------------------------------------------------
    // Timestamps, measured where the bridge meets the transport
    // ------------------------------------------------------------------
    logic [63:0] now;
    logic tx_open, rx_open;
    logic clear_logs;
    logic [63:0] tx_count, rx_count;
    logic [63:0] rx_first_pending;

    (* ram_style = "block" *) logic [63:0] tx_log [LOG_DEPTH];
    (* ram_style = "block" *) logic [127:0] rx_log [LOG_DEPTH];

    wire tx_beat = m_axis_peer_send[0].tvalid && m_axis_peer_send[0].tready;
    wire rx_beat = s_axis_peer_recv[0].tvalid && s_axis_peer_recv[0].tready;

    always_ff @(posedge aclk) begin
        if (tx_beat && !tx_open)
            tx_log[tx_count[LOG_W-1:0]] <= now;
        if (rx_beat && s_axis_peer_recv[0].tlast)
            rx_log[rx_count[LOG_W-1:0]] <= {now, rx_open ? rx_first_pending : now};
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            now <= '0;
            tx_open <= 1'b0;
            rx_open <= 1'b0;
            tx_count <= '0;
            rx_count <= '0;
        end else begin
            now <= now + 1'b1;
            if (tx_beat) tx_open <= !m_axis_peer_send[0].tlast;
            if (rx_beat) rx_open <= !s_axis_peer_recv[0].tlast;
            if (rx_beat && !rx_open) rx_first_pending <= now;
            if (clear_logs) begin
                tx_count <= '0;
                rx_count <= '0;
            end else begin
                if (tx_beat && !tx_open) tx_count <= tx_count + 1'b1;
                if (rx_beat && s_axis_peer_recv[0].tlast) rx_count <= rx_count + 1'b1;
            end
        end
    end

    // ------------------------------------------------------------------
    // Control registers
    // ------------------------------------------------------------------
    logic [4:0] control_q;
    logic [LOG_W-1:0] log_index;
    logic [63:0] tx_entry;
    logic [127:0] rx_entry;
    peer_link_status_t st;

    assign st = peer_status[0];
    assign peer_control[0].reset_request = control_q[0];
    assign peer_control[0].clear_faults = control_q[1];
    assign peer_control[0].loopback = control_q[4:2];

    // Log entries are read one cycle after the index changes; the read
    // response is issued two cycles after the address, so it sees them.
    always_ff @(posedge aclk) begin
        tx_entry <= tx_log[log_index];
        rx_entry <= rx_log[log_index];
    end

    logic [11:0] read_address;
    logic [63:0] read_data;
    logic [63:0] control_reads, control_writes;
    logic [31:0] tx_hold_dropped;
    always_ff @(posedge aclk) begin
        if (!aresetn) tx_hold_dropped <= '0;
        else if (tx_hold_oversize) tx_hold_dropped <= tx_hold_dropped + 1'b1;
    end
    always_comb begin
        read_data = '0;
        case ({read_address[11:3], 3'b000})
            12'h000: read_data = {32'h50425247, 16'd2, 16'(LOG_DEPTH)};
            12'h008: read_data = {16'd0, st.last_fault, st.fault, 10'd0, st.channel_up, st.lane_up, st.link_up};
            12'h010: read_data = {st.epochs_ended, st.epoch};
            12'h018: read_data = st.rx_frames;
            12'h020: read_data = st.rx_beats;
            12'h028: read_data = {st.tx_discarded_beats, st.rx_dropped_frames};
            12'h030: read_data = st.tx_frames;
            12'h038: read_data = st.tx_beats;
            12'h040: read_data = {st.soft_errors, st.integrity_errors};
            12'h048: read_data = {st.pause_requests, st.hard_errors};
            12'h050: read_data = st.pause_cycles;
            12'h058: read_data = {32'd0, st.rx_buffer_capacity, st.rx_buffer_high_water};
            12'h060: read_data = now;
            12'h068: read_data = tx_count;
            12'h070: read_data = rx_count;
            12'h078: read_data = 64'(log_index);
            12'h080: read_data = {59'd0, control_q};
            12'h088: read_data = tx_entry;
            12'h090: read_data = rx_entry[63:0];
            12'h098: read_data = rx_entry[127:64];
            12'h0a0: read_data = control_reads;
            12'h0a8: read_data = control_writes;
            12'h0b0: read_data = {16'(tx_hold_occupancy), 16'(TX_MAX_FRAME_BEATS), tx_hold_dropped};
            default: read_data = '0;
        endcase
    end

    logic [1:0] read_stage;
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            read_stage <= '0;
            s_axi_ctrl.rvalid <= 1'b0;
            control_reads <= '0;
        end else begin
            if (s_axi_ctrl.rvalid && s_axi_ctrl.rready)
                s_axi_ctrl.rvalid <= 1'b0;
            if (s_axi_ctrl.arvalid && s_axi_ctrl.arready) begin
                read_address <= s_axi_ctrl.araddr[11:0];
                read_stage <= 2'd1;
                control_reads <= control_reads + 1'b1;
            end else if (read_stage == 2'd1) begin
                read_stage <= 2'd2;
            end else if (read_stage == 2'd2) begin
                s_axi_ctrl.rdata <= read_data;
                s_axi_ctrl.rresp <= 2'b00;
                s_axi_ctrl.rvalid <= 1'b1;
                read_stage <= 2'd0;
            end
        end
    end
    assign s_axi_ctrl.arready = read_stage == 2'd0 && !s_axi_ctrl.rvalid;

    logic aw_held, w_held;
    logic [11:0] write_address;
    logic [63:0] write_data;
    logic [7:0] write_strb;
    logic [15:0] log_index_written;
    always_comb begin
        log_index_written = 16'(log_index);
        if (write_strb[0]) log_index_written[7:0] = write_data[7:0];
        if (write_strb[1]) log_index_written[15:8] = write_data[15:8];
    end
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            aw_held <= 1'b0;
            w_held <= 1'b0;
            s_axi_ctrl.bvalid <= 1'b0;
            control_q <= '0;
            clear_logs <= 1'b0;
            log_index <= '0;
            control_writes <= '0;
        end else begin
            clear_logs <= 1'b0;
            if (s_axi_ctrl.bvalid && s_axi_ctrl.bready)
                s_axi_ctrl.bvalid <= 1'b0;
            if (s_axi_ctrl.awvalid && s_axi_ctrl.awready) begin
                aw_held <= 1'b1;
                write_address <= s_axi_ctrl.awaddr[11:0];
            end
            if (s_axi_ctrl.wvalid && s_axi_ctrl.wready) begin
                w_held <= 1'b1;
                write_data <= s_axi_ctrl.wdata;
                write_strb <= s_axi_ctrl.wstrb;
            end
            if (aw_held && w_held && !s_axi_ctrl.bvalid) begin
                aw_held <= 1'b0;
                w_held <= 1'b0;
                s_axi_ctrl.bvalid <= 1'b1;
                s_axi_ctrl.bresp <= 2'b00;
                control_writes <= control_writes + 1'b1;
                case ({write_address[11:3], 3'b000})
                    12'h078: log_index <= log_index_written[LOG_W-1:0];
                    12'h080: begin
                        if (write_strb[0]) control_q <= write_data[4:0];
                        if (write_strb[1]) clear_logs <= write_data[8];
                    end
                    default: ;
                endcase
            end
        end
    end
    assign s_axi_ctrl.awready = !aw_held && !s_axi_ctrl.bvalid;
    assign s_axi_ctrl.wready = !w_held && !s_axi_ctrl.bvalid;

    initial begin
        if (N_PEER_LINKS != 1)
            $fatal(1, "peer_host_bridge supports one peer link");
        if ((LOG_DEPTH & (LOG_DEPTH - 1)) != 0)
            $fatal(1, "peer_host_bridge LOG_DEPTH must be a power of two");
        if (LOG_DEPTH > 65536)
            $fatal(1, "peer_host_bridge LOG_DEPTH must fit the 16-bit log index");
        if ((TX_HOLD_DEPTH & (TX_HOLD_DEPTH - 1)) != 0 || TX_HOLD_DEPTH > 32768)
            $fatal(1, "peer_host_bridge TX_HOLD_DEPTH must be a power of two up to 32768");
    end
endmodule
