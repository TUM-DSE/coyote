`timescale 1ns / 1ps

// Width conversion and flow control between 512-bit peer beats and the
// 256-bit Aurora 64B/66B four-lane user interface. All modules run in the
// Aurora user-clock domain.
//
// Byte order: byte b of a 512-bit beat (bits 8b+7:8b, keep bit b) is byte b
// of the frame. The low 256-bit half is transferred first.

// Converts 512-bit beats into one or two 256-bit transfers. A beat whose
// upper keep half is empty is sent as a single transfer.
module peer_aurora_tx_512_to_256 (
    input  logic         aclk,
    input  logic         aresetn,
    input  logic [511:0] s_tdata,
    input  logic [63:0]  s_tkeep,
    input  logic         s_tlast,
    input  logic         s_tvalid,
    output logic         s_tready,
    output logic [255:0] m_tdata,
    output logic [31:0]  m_tkeep,
    output logic         m_tlast,
    output logic         m_tvalid,
    input  logic         m_tready
);
    logic         high_valid;
    logic [255:0] high_data;
    logic [31:0]  high_keep;
    logic         high_last;
    logic         high_present;

    assign high_present = |s_tkeep[63:32];
    assign s_tready = !high_valid && m_tready;
    assign m_tvalid = high_valid || s_tvalid;
    assign m_tdata = high_valid ? high_data : s_tdata[255:0];
    assign m_tkeep = high_valid ? high_keep : s_tkeep[31:0];
    assign m_tlast = high_valid ? high_last : (s_tlast && !high_present);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            // The high-half payload is inaccessible while high_valid is clear.
            high_valid <= 1'b0;
        end else begin
            if (high_valid && m_tready)
                high_valid <= 1'b0;
            if (!high_valid && s_tvalid && s_tready && high_present) begin
                high_valid <= 1'b1;
                high_data <= s_tdata[511:256];
                high_keep <= s_tkeep[63:32];
                high_last <= s_tlast;
            end
        end
    end
endmodule

// Packs the push-only 256-bit receive stream into 512-bit beats. A frame
// ending in a low half is completed with an empty upper half. The output is
// registered and has no ready: the next stage always accepts.
module peer_aurora_rx_256_to_512 (
    input  logic         aclk,
    input  logic         aresetn,
    input  logic [255:0] s_tdata,
    input  logic [31:0]  s_tkeep,
    input  logic         s_tlast,
    input  logic         s_tvalid,
    output logic [511:0] m_tdata,
    output logic [63:0]  m_tkeep,
    output logic         m_tlast,
    output logic         m_tvalid
);
    logic         have_low;
    logic [255:0] low_data;
    logic [31:0]  low_keep;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            // Payload registers are inaccessible while the valid bits are
            // clear, so reset stays off the wide registers.
            have_low <= 1'b0;
            m_tvalid <= 1'b0;
        end else begin
            m_tvalid <= s_tvalid && (have_low || s_tlast);
            if (s_tvalid) begin
                if (have_low || s_tlast) begin
                    have_low <= 1'b0;
                end else begin
                    have_low <= 1'b1;
                end
            end
        end
    end

    always_ff @(posedge aclk) begin
        if (s_tvalid && !(have_low || s_tlast)) begin
            low_data <= s_tdata;
            low_keep <= s_tkeep;
        end
        if (s_tvalid && (have_low || s_tlast)) begin
            m_tdata <= have_low ? {s_tdata, low_data} : {256'b0, s_tdata};
            m_tkeep <= have_low ? {s_tkeep, low_keep} : {32'b0, s_tkeep};
            m_tlast <= s_tlast;
        end
    end
endmodule

// Immediate native flow control from receive-buffer occupancy. While the
// threshold is asserted the maximum pause is requested, and the request is
// repeated every REFRESH_CYCLES so a bounded pause count cannot expire while
// the buffer is still above the threshold. Each command occupies the reverse
// channel, so the request is not repeated every cycle. Once occupancy falls
// below the threshold a zero pause resumes the remote transmitter.
module peer_aurora_nfc_controller #(
    parameter int REFRESH_CYCLES = 64
) (
    input  logic        aclk,
    input  logic        aresetn,
    input  logic        fifo_almost_full,
    output logic [15:0] command_data,
    output logic        command_valid,
    input  logic        command_ready,
    output logic        pause_command   // one cycle per accepted pause command
);
    localparam int REFRESH_W = $clog2(REFRESH_CYCLES + 1);
    logic paused;
    logic [REFRESH_W-1:0] refresh_count;

    assign pause_command = command_valid && command_ready && command_data != 16'h0000;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            command_data <= '0;
            command_valid <= 1'b0;
            paused <= 1'b0;
            refresh_count <= '0;
        end else begin
            if (command_valid && command_ready)
                command_valid <= 1'b0;
            if (refresh_count != 0)
                refresh_count <= refresh_count - 1'b1;
            if (fifo_almost_full) begin
                paused <= 1'b1;
                if ((!paused || refresh_count == 0) &&
                    (!command_valid || command_ready)) begin
                    command_data <= 16'hffff;
                    command_valid <= 1'b1;
                    refresh_count <= REFRESH_W'(REFRESH_CYCLES);
                end
            end else if (paused && (!command_valid || command_ready)) begin
                refresh_count <= '0;
                paused <= 1'b0;
                command_data <= 16'h0000;
                command_valid <= 1'b1;
            end
        end
    end
endmodule
