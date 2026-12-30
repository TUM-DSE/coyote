`timescale 1ns / 1ps

// Byte-lane mapping between the peer transport and the Aurora 64B/66B user
// interface. This mapping is part of the peer wire contract
// (aurora64b66b-4x25g78-nfc-crc-bytelane, version 1).
//
// Aurora declares its vectors in ascending order: keep bit j and data bits
// [8j:8j+7] (bit 8j most significant) describe frame byte j, and a final
// transfer keeps a contiguous prefix of bytes. The transport uses
// descending vectors with frame byte j at bits [8j+7:8j] and keep bit j.
// Keep bit j therefore maps to keep bit j, and bits are reversed only within
// each byte. Reversing whole vectors instead would put the valid bytes of a
// partial final transfer at the wrong end; full transfers cannot reveal it.
module peer_aurora_byte_lanes (
    input  logic [255:0] tx_tdata,
    input  logic [31:0]  tx_tkeep,
    output logic [0:255] ip_tx_tdata,
    output logic [0:31]  ip_tx_tkeep,
    input  logic [0:255] ip_rx_tdata,
    input  logic [0:31]  ip_rx_tkeep,
    output logic [255:0] rx_tdata,
    output logic [31:0]  rx_tkeep,
    input  logic [0:3]   ip_lane_up,
    output logic [3:0]   lane_up
);
    for (genvar byte_index = 0; byte_index < 32; byte_index++) begin : g_byte
        assign ip_tx_tkeep[byte_index] = tx_tkeep[byte_index];
        assign rx_tkeep[byte_index] = ip_rx_tkeep[byte_index];
        for (genvar bit_index = 0; bit_index < 8; bit_index++) begin : g_bit
            assign ip_tx_tdata[byte_index * 8 + bit_index] = tx_tdata[byte_index * 8 + 7 - bit_index];
            assign rx_tdata[byte_index * 8 + 7 - bit_index] = ip_rx_tdata[byte_index * 8 + bit_index];
        end
    end
    for (genvar lane = 0; lane < 4; lane++) begin : g_lane
        assign lane_up[lane] = ip_lane_up[lane];
    end
endmodule
