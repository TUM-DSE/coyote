`timescale 1ns / 1ps

// Wire-contract check of the Aurora byte-lane mapping: frame byte j of a
// transport transfer must appear as Aurora byte j (ascending vector, MSB at
// the lowest index) with keep bit j, so a partial final transfer keeps a
// contiguous prefix in Aurora's convention; the receive mapping inverts it.
module peer_aurora_byte_lanes_tb;
    logic [255:0] tx_tdata, rx_tdata;
    logic [31:0] tx_tkeep, rx_tkeep;
    logic [0:255] ip_data;
    logic [0:31] ip_keep;
    logic [3:0] lane_up;

    peer_aurora_byte_lanes dut (
        .tx_tdata(tx_tdata), .tx_tkeep(tx_tkeep),
        .ip_tx_tdata(ip_data), .ip_tx_tkeep(ip_keep),
        .ip_rx_tdata(ip_data), .ip_rx_tkeep(ip_keep),
        .rx_tdata(rx_tdata), .rx_tkeep(rx_tkeep),
        .ip_lane_up(4'b1000), .lane_up(lane_up)
    );

    int errors = 0;
    logic [31:0] seed = 32'hc0ffee11;

    initial begin
        for (int bytes = 1; bytes <= 32; bytes++) begin
            for (int trial = 0; trial < 8; trial++) begin
                for (int w = 0; w < 8; w++) begin
                    seed ^= seed << 13; seed ^= seed >> 17; seed ^= seed << 5;
                    tx_tdata[32*w +: 32] = seed;
                end
                tx_tkeep = (bytes == 32) ? 32'hffff_ffff : ((32'd1 << bytes) - 1);
                #1;
                for (int j = 0; j < 32; j++) begin
                    logic [7:0] ip_byte;
                    for (int b = 0; b < 8; b++) ip_byte[7 - b] = ip_data[8 * j + b];
                    if (ip_keep[j] != (j < bytes)) begin
                        $display("ERROR keep: bytes=%0d lane %0d", bytes, j); errors++;
                    end
                    if (ip_byte != tx_tdata[8 * j +: 8]) begin
                        $display("ERROR byte: lane %0d %h != %h", j, ip_byte, tx_tdata[8 * j +: 8]); errors++;
                    end
                end
                if (rx_tdata != tx_tdata || rx_tkeep != tx_tkeep) begin
                    $display("ERROR receive mapping is not the inverse"); errors++;
                end
            end
        end
        if (lane_up != 4'b0001) begin
            $display("ERROR lane order %b", lane_up); errors++;
        end
        if (errors != 0) $fatal(1, "peer_aurora_byte_lanes_tb FAILED (%0d)", errors);
        $display("PASS peer_aurora_byte_lanes_tb");
        $finish;
    end
endmodule
