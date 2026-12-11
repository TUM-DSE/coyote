######################################################################################
# Coyote Example 17: QLINK
#
# Low-latency QEC syndrome transport between two FPGAs over a raw GTY lane on
# QSFP1 (12.5 Gbps, no 8B/10B, buffer bypass). See ../README.md.
######################################################################################

cmake_minimum_required(VERSION 3.5)
set(CYT_DIR ${CMAKE_SOURCE_DIR}/../../../)
set(CMAKE_MODULE_PATH ${CMAKE_MODULE_PATH} ${CYT_DIR}/cmake)
find_package(CoyoteHW REQUIRED)

project(example_19_qlink_tree)
message("*** Coyote Example 19: QLink tree on two boards [Hardware] ***")

set(N_REGIONS 1)

# System (aclk) clock: 250 MHz, not the fork's 400 MHz default.
#
# aclk drives the shell's AXI4-Lite control interconnect and this vFPGA's CSR /
# table-RAM write port -- NOT the protocol core, which runs entirely on the
# GT-derived transmit clock (txoutclk, ~402 MHz). At ACLK_F=400 the shell
# control interconnect (design_ctrl clk_wiz, m0x couplers) was the design's
# worst timing path (WNS -0.743 ns, ~9100 failing endpoints), route-dominated
# congestion near this region. QLINK sends only CSR reads/writes over that
# interconnect -- no host DMA in the datapath -- so the control plane has all
# the bandwidth it needs at 250 MHz, and the 4 ns period clears those paths
# with margin. Raise this only if a future CSR-bound workload needs it.
set(ACLK_F 250)

# Raw GTY on QSFP1: single lane, 12.5 Gbps raw. Presents the same 256-bit AXIS
# interface to the vFPGA that EN_AURORA_1 does, so the dynamic and user
# templates are shared. The two are mutually exclusive (same cage, same
# vFPGA ports) and CMake will error if both are set.
set(EN_QLINK_GTY 1)
set(EN_AURORA_1  0)

set(EN_NET_0  0)
set(EN_NET_1  0)
set(EN_RDMA   0)
set(EN_TCP    0)

# QLINK needs no host DMA -- syndromes are generated and checked in fabric, and
# only CSRs cross PCIe -- but EN_STRM must stay 1 anyway.
#
# With EN_STRM=0 and no card memory, hw/hdl/mmu/tlb_fsm.sv fails to elaborate:
# ST_CARD_SEND is declared only under `ifdef EN_MEM (line ~118), yet the `else
# branch of `ifdef EN_STRM assigns it unguarded (lines ~546 and ~559). That
# combination is untested upstream -- every other example enables one or the
# other. Cheaper to keep the host stream infrastructure built and unused than to
# patch shared Coyote code; the vFPGA ties off axis_host_recv/send anyway.
set(EN_STRM   1)
set(N_STRM_AXI 1)

set(BUILD_OPT 1)

validation_checks_hw()

load_apps (
    VFPGA_C0_0 "src"
)

create_hw()
