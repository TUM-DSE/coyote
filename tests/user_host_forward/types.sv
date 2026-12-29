// SPDX-License-Identifier: MIT
// Copyright (c) 2026, Systems Group, ETH Zurich
`timescale 1ns/1ps

package lynxTypes;
    localparam integer AXI_DATA_BITS = 512;
    localparam integer AXI_ADDR_BITS = 64;
    localparam integer AXI_ID_BITS = 6;
    localparam integer AXIL_DATA_BITS = 64;
    localparam integer PID_BITS = 6;
    localparam integer OPCODE_BITS = 5;
    localparam integer STRM_BITS = 2;
    localparam integer N_REGIONS_BITS = 2;
    localparam integer DEST_BITS = 4;
    localparam integer VADDR_BITS = 48;
    localparam integer LEN_BITS = 28;
    localparam integer OFFS_BITS = 6;
    localparam integer PMTU_HOST = 4096;
    localparam time INPUT_TIMING = 1;
    localparam time OUTPUT_TIMING = 1;

    typedef struct packed {
        logic [OPCODE_BITS-1:0] opcode;
        logic [STRM_BITS-1:0] strm;
        logic [N_REGIONS_BITS-1:0] vfid;
        logic [PID_BITS-1:0] pid;
        logic [DEST_BITS-1:0] dest;
        logic last;
        logic [VADDR_BITS-1:0] vaddr;
        logic [LEN_BITS-1:0] len;
        logic actv;
        logic host;
        logic [OFFS_BITS-1:0] offs;
        logic [128-OFFS_BITS-2-VADDR_BITS-LEN_BITS-1-DEST_BITS-N_REGIONS_BITS-PID_BITS-STRM_BITS-OPCODE_BITS-1:0] rsrvd;
    } req_t;
endpackage

interface metaIntf #(parameter type STYPE = lynxTypes::req_t) (
    input logic aclk,
    input logic aresetn
);
    logic valid;
    logic ready;
    STYPE data;
    modport s(input valid, data, output ready);
    modport m(output valid, data, input ready);
endinterface
