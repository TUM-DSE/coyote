# SPDX-License-Identifier: MIT
# Copyright (c) 2026, Systems Group, ETH Zurich
{ pkgs, coyoteRoot }:
pkgs.runCommand "coyote-user-host-forward-check"
  {
    nativeBuildInputs = [
      (pkgs.python3.withPackages (ps: [ ps.jinja2 ]))
      pkgs.verilator
      pkgs.stdenv.cc
      pkgs.gnumake
    ];
  }
  ''
    python3 ${coyoteRoot}/tests/user_host_forward/render.py
    verilator --binary --timing --assert -Wno-fatal --top-module tb \
      -I${coyoteRoot}/hw/hdl/pkg \
      ${coyoteRoot}/tests/user_host_forward/types.sv \
      ${coyoteRoot}/hw/hdl/pkg/axi_intf.sv \
      ${coyoteRoot}/hw/hdl/common/queues/fifo.sv \
      ${coyoteRoot}/hw/hdl/common/queues/queue_meta.sv \
      ${coyoteRoot}/hw/hdl/user/req/req_parser.sv \
      ${coyoteRoot}/hw/hdl/common/regs/meta_reg.sv \
      ${coyoteRoot}/hw/hdl/common/regs/axis_reg.sv \
      ${coyoteRoot}/tests/user_host_forward/ip_models.sv \
      ${coyoteRoot}/hw/hdl/user/credits/local_forward_host_rd.sv \
      ${coyoteRoot}/hw/hdl/user/credits/local_forward_host_wr.sv \
      ${coyoteRoot}/tests/user_host_forward/tb.sv
    ./obj_dir/Vtb
    touch "$out"
  ''
