######################################################################################
# This file is part of the Coyote <https://github.com/fpgasystems/Coyote>
# 
# MIT Licence
# Copyright (c) 2025, Systems Group, ETH Zurich
# All rights reserved.
# 
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:

# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.

# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
######################################################################################

############################################
##         COYOTE HARDWARE PACKAGE        ##
############################################
# @brief Set-up the necessary config, dependencies and software to build the Coyote hardware

cmake_minimum_required(VERSION 3.16)

set(IPREPO_DIR ${CMAKE_BINARY_DIR}/iprepo)
file(MAKE_DIRECTORY ${IPREPO_DIR})

############################################
##            USER CONFIGURATION          ##
############################################
# Target FPGA device; supported Alveo U55C, Alveo U280, Alveo U250, Alveo U200, Alveo V80
set(FDEV_NAME "0" CACHE STRING "Target FPGA device")

##
## BUILD CONFIGURATION
##

# Number of vFPGAs
set(N_REGIONS 1 CACHE STRING "Number of vFPGAs")

# Re-builds the static layer of Coyote, alongside the standard shell and app build
# Not recommended for most users, as the static layer is not configurable and will very rarey require code changes
set(BUILD_STATIC 0 CACHE STRING "Static build flow: static + shell")

# Builds the Coyote shell (dynamic + app layer) and links against an existing static layer checkpoint
# Recommended for most users, since it's much faster than BUILD_STATIC and the shell is the configurable part of Coyote
set(BUILD_SHELL 1 CACHE STRING "Build shell, linking against existing design check-point")

# With BUILD_STATIC=1, black-box the shell after routing and write the locked
# static checkpoint (static_routed_locked.dcp) for later shell builds. A static
# build used only for its own bitstream can skip this with STATIC_LOCK=0; the
# bitstream always comes from shell_routed.dcp.
set(STATIC_LOCK 1 CACHE STRING "Write the locked static checkpoint in static builds")

# Build the user logic (vFPGA) and link it against an existing shell 
set(BUILD_APP 0 CACHE STRING "Build app portion of the design (on top of existing shell config)")

# Packetization sizes [B]; transfers larger than these are split into multiple packets
set(PMTU_HOST 4096 CACHE STRING "Host DMA packetization size [B]")
set(PMTU_CARD 4096 CACHE STRING "Card memory packetization size [B]")
set(PMTU_RDMA 4096 CACHE STRING "RDMA packetization size [B]")
set(PMTU_TCP 32768 CACHE STRING "TCP packetization size [B]")
# Deprecated; if set, overrides PMTU_HOST, PMTU_CARD and PMTU_RDMA
set(PMTU_BYTES -1 CACHE STRING "Deprecated packetization size [B]")

# Unit tests/Simulation
set(UNIT_TEST_DIR "${CMAKE_SOURCE_DIR}/unit-tests" CACHE STRING "Path to the unit-test folder.")
set(SIM_DPI_LIB_NAME "coyote_sim" CACHE STRING "Name of the DPI-C library to link for simulation WITHOUT the '.so' extension.")
set(SIM_CLOCK_PERIOD "4ns" CACHE STRING "Clock period used in the simulation. Can have one of the following extensions: fs, ps, ns, us, ms, sec")
set(SIM_EXTERNAL_DYNAMIC_SERVICE 0 CACHE STRING "Include the registered external dynamic service in the integration simulation")

##
## MEMORY & STREAMS
##

# Enable streams from host
set(EN_STRM 1 CACHE STRING "Enable host streams")
set(EN_USER_HOST_OUTPUT_REG 0 CACHE BOOL "Register the application host-stream output boundary")
# With an external dynamic service between the host streams and the application
# regions, the service decides which region receives host data and which
# region's output a host write carries. Per-vFPGA credits in the application
# wrappers would then hold data for regions that issued no request.
set(EN_USER_HOST_FORWARD 0 CACHE BOOL "Forward application host streams without per-vFPGA credits; the external dynamic service owns host flow control")
set(EN_DEBUG_RESET_COPIES 0 CACHE BOOL "Export independent same-cycle Versal debug reset outputs")
set(EN_APP_RESET_COPIES 0 CACHE BOOL "Export independent same-cycle Versal application reset outputs")

# Number of parallel streams from host (per vFPGA)
set(N_STRM_AXI 1 CACHE STRING "Number of host streams")

# Optional direct FPGA-to-FPGA peer link owned by the external dynamic service.
# The service declares PEER_ENDPOINTS in register_dynamic_service(); the
# backend selects the transport. aurora_gtm: Aurora 64B/66B on a V80 GTM QSFP
# cage (PEER_QSFP 0 or 3), resident in the shell.
set(EN_PEER 0 CACHE STRING "Enable the direct FPGA-to-FPGA peer link")
set(PEER_BACKEND "none" CACHE STRING "Peer backend: none, aurora_gtm")
set_property(CACHE PEER_BACKEND PROPERTY STRINGS none aurora_gtm)
set(PEER_QSFP 3 CACHE STRING "V80 QSFP cage of the aurora_gtm peer backend (0 or 3)")

# Number of processor-neutral logical co-processor ports per vFPGA. Physical
# processor providers are registered independently and bind at runtime.
set(N_COPROCESSOR_PORTS 0 CACHE STRING "Number of logical co-processor ports")

# Enable streams from card memory (HBM/DDR)
set(EN_MEM 0 CACHE STRING "Enable memory streams")

# Number of parallel streams from card memory (per vFPGA)
set(N_CARD_AXI 1 CACHE STRING "Number of memory streams")

# Enable automatic placement of DDRs (only applicable for DDR-enabled UltraScale+ devices)
set(DDR_AUTO 1 CACHE STRING "Automatic placement of DDRs")

# Striping fragmentation size
# NOTE: On UltraScale+ HBM devices, this variable has no effect, since striping is done through the RAMA IP with the default fragmentation size
set(STRIPE_FRAG_SIZE 1024 CACHE STRING "Stripe fragment size")

# Concatenate HBM bank ports to achieve higher throughput
# Currently only supported on HBM-enabled UltraScale+ devices; may be supported on Versal devices in the future
set(HBM_SPLIT 0 CACHE STRING "Concatenate HBM ports to achieve higher throughput")

# HBM implementation on Versal devices; parameter ignored on UltraScale+ devices
# See hw/bd/versal/cr_hbm.tcl for more details
set(HBM_IMPL "unified" CACHE STRING "HBM implementation on Versal devices, available: unified or block")

set(DATA_DEST_BITS 4 CACHE STRING "Number of bits used to address the coyote stream index.")
set(VADDR_BITS 48 CACHE STRING "Bits of a virtual address used e.g. in the MMU.")

##
## TLB
##
# Regular-pages TLB size; TLB size is 2 ** 10; increase if facing page faults but keep in mind BRAM usage
set(TLBS_S 10 CACHE STRING "TLB (small) size")

# Regular-pages TLB associativity
set(TLBS_A 4 CACHE STRING "TLB (small) associativity")

# Regular-pages TLB page order: 2 ^ TLBS_BITS should corresponds to your regular page size (2 ^ 12 = 4KB, indeed regular page in Linux)
# Modify only if page size is not 4KB
set(TLBS_BITS 12 CACHE STRING "TLB (small) page order")

# Huge-pages TLB size; TLB size is 2 ** 9; increase if facing page faults but keep in mind BRAM usage
set(TLBL_S 9 CACHE STRING "TLB (huge) size")

# Huge-pages TLB associativity
set(TLBL_A 2 CACHE STRING "TLB (huge) associativity")

# Huge-pages TLB page order: 2 ^ TLBL_BITS should corresponds to your huge page size (2 ^ 21 = 2MB, indeed huge page in Linux)
# Modify only if page size is not 2MB; e.g. if you use 1GB huge pages
set(TLBL_BITS 21 CACHE STRING "TLB (huge) page order")

# Use NRU eviction policy
set(EN_NRU 0 CACHE STRING "Enable NRU eviction policy")

# Number of outstanding requests in MMU
set(N_TLB_ACTV 16 CACHE STRING "Number of outstanding packets in MMU")

##
## NETWORKING
##
# Enable RDMA stack
set(EN_RDMA 0 CACHE STRING "Enable RDMA stack")

# Number of RDMA streams, per vFPGA
set(N_RDMA_AXI 1 CACHE STRING "Number of RDMA streams")

# Enable TCP/IP stack
set(EN_TCP 0 CACHE STRING "Enable TCP/IP stack.")

# Number of TCP/IP streams, per vFPGA
set(N_TCP_AXI 1 CACHE STRING "Number of TCP/IP streams")

# Packet sniffer
set(EN_SNIFFER 0 CACHE STRING "Enable packet sniffer.")
set(SNIFFER_VFPGA_ID 0 CACHE STRING "ID of vFPGA to receive packet sniffer data stream.")

# Raw Ethernet: hand whole frames straight to one vFPGA, bypassing the network
# stack (IP handler, ICMP server, MAC/IP encode, ARP server). The vFPGA owns
# the entire frame - destination MAC, source MAC, EtherType and payload - and
# gets a bidirectional 512-bit AXI4-Stream pair plus the MAC's bring-up status.
#
# This is the only supported networking mode on Versal/V80 today: the stack's
# four HLS cores come from the fpga-network-stack submodule and have not been
# built for a Versal part. Mutually exclusive with EN_RDMA, EN_TCP, EN_SNIFFER
# and EN_STATS, all of which need the stack that this mode removes.
set(EN_NET_RAW 0 CACHE STRING "Raw Ethernet to a single vFPGA, network stack bypassed")
set(NET_RAW_VFPGA_ID 0 CACHE STRING "ID of vFPGA to receive the raw Ethernet stream")

# Use QSFP port 0
set(EN_NET_0 1 CACHE STRING "QSFP port 0")

# Use QSFP port 1
set(EN_NET_1 0 CACHE STRING "QSFP port 1")

# Aurora 64B/66B on QSFP1 (4 lanes @ 25.78125 Gbps).
# Mutually exclusive with EN_NET_1 (both occupy the same physical QSFP1 cage).
# When EN_AURORA_1=1, the shell instantiates an Aurora IP in parallel to CMAC
# (which stays on QSFP0 when EN_NET_0=1). Aurora's user-side AXIS is brought
# into each vFPGA as axis_aurora_rx / axis_aurora_tx.
set(EN_AURORA_1 0 CACHE STRING "Enable Aurora 64B/66B on QSFP1")

# Number of Aurora streams per vFPGA (currently always 1; reserved for future fan-out)
set(N_AURORA_AXI 1 CACHE STRING "Number of Aurora streams per vFPGA")

##
## AVED MANAGEMENT CONTROL (AMC) firmware bringup on V80
##
# When EN_AMC=1, the V80 shell adds:
#   - GCQ (Generic Command Queue) IP between PCIe (S00) and APU/RPU (S01)
#   - Optional HW Discovery + UUID ROM (Tier 1 from docs/AVED_vs_Coyote.md row 4/6)
# Plus the build flow gains an AMC firmware pass that emits amc.elf and merges
# it into the PMC BIF.
#
# Requires AVED's iprepo (cmd_queue_v2_0, hw_discovery_v1_0, shell_utils_uuid_rom_v2_0).
# AVED_IPREPO_PATH must explicitly identify AVED/hw/<release>/src/iprepo.
set(EN_AMC 0 CACHE STRING "Enable AVED Management Control (AMC) firmware integration on V80")
set(AVED_IPREPO_PATH "" CACHE PATH "AVED iprepo containing cmd_queue, hw_discovery, uuid_rom IPs")

# When EN_APU=1, the V80 shell additionally gives the A72 (APU) a NoC master into
# DDR4 (versal_cips_0/NOC_FPD_AXI_0 -> axi_noc_0/S04_AXI -> M00_INI), enlarges BAR4
# to 512 MB with a 256 MB host window onto DDR, and replaces the vFPGA axi_ctrl
# tie-off with a reachability probe. This is the hardware Linux on the A72 needs;
# see docs/superpowers/specs/2026-08-18-a72-linux-vfpga-design.md.
#
# It shares the DDR4 controller, the M00_INI route to it and the PMC->DDR load
# path with EN_AMC but does not require it. The APU changes only the static layer,
# so it also works with application-level reconfiguration (EN_PR=1), where the
# static is re-implemented with the shell and the full image gets the A72 image.
set(EN_APU 0 CACHE STRING "Enable A72/APU (Linux) integration on V80")

# With EN_APU=1, EN_APU_DIRECT_CTRL=1 adds a direct A72 control window next to
# the A72's view of the shell control map. M_AXI_FPD enters a port in the
# static layer that keeps the shell window at 0x4_0000_0000 (256 MB, through
# the static SmartConnect as before) and serves the direct window at
# 0x4_1000_0000 (256 MB, same layout): vFPGA i's user window at
# +0x10_0000 + i * 0x4_0000 + 0x2_0000 reaches that vFPGA's control port over
# one clock crossing, without the SmartConnects, width converters and register
# arrays of the shell path. Only vFPGA user windows answer there (DECERR
# elsewhere); +0x0 holds an identity/scratch register at the port.
# APU_DIRECT_CTRL_STAGES register slices sit between the crossing and each
# vFPGA port (timing on large floorplans).
set(EN_APU_DIRECT_CTRL 0 CACHE STRING "Enable the direct A72 control window (requires EN_APU)")
set(APU_DIRECT_CTRL_STAGES 1 CACHE STRING "Register slices between the direct A72 window crossing and each vFPGA")

# The PLM that Vivado builds for a V80 static whose CIPS enables a PS UART (every
# static rebuilt from hw/bd/versal/cr_pci.tcl; the shipped static has none) prints its
# boot log to UART0, and with those prints CPM5 PCIe link training stalls after a PDI
# load. By default bitgen therefore rebuilds that PLM without UART prints (see
# scripts/impl/plm_no_uart_print.sh); the log stays in the PLM's memory buffer.
# Set to 1 to keep Vivado's PLM with the UART log, e.g. to debug boot on a board
# whose PCIe link is not needed.
set(V80_PLM_UART_LOG 0 CACHE STRING "Keep the PLM boot log on the V80 PS UART (breaks CPM5 PCIe link-up)")

##
## RECONFIGURATION
##
# Enable application (vFPGA) reconfiguration
set(EN_PR 0 CACHE STRING "Enable application-level (vFPGA) reconfiguration")

# Number of PR configurations; in total N_CONFIG x N_REGION apps must be provided; for more details see Example 9: Partial Reconfiguration
set(N_CONFIG 1 CACHE STRING "Number of PR configurations (for each vFPGA)")

# Floorplan for PR; for more details on floorplans, Example 9: Partial Reconfiguration 
set(FPLAN_PATH 0 CACHE STRING "Path to vFPGA floorplan; only applicable if EN_PR=1")

# Number of clock cycles after which the loaded app is considered valid (due to the ICAP done signal being lost if crossing SLR regions on the U55C)
set(EOS_TIME 1000000 CACHE STRING "End of startup time.")

# Enable inter-vFPGA AXI-Stream ring
# When EN_P2P=1 and N_REGIONS>1, each vFPGA exposes axis_p2p_send (master) and
# axis_p2p_recv (slave) ports at AXI_DATA_BITS wide. In dynamic_top these are
# wired in a ring: wrapper[i].axis_p2p_send -> wrapper[(i+1) mod N].axis_p2p_recv.
# Provides zero-DRAM inter-vFPGA data movement for pipelined multi-vFPGA
# workloads. On Versal, the ring wires cross SLR boundaries via SLLs.
# Future: replace ring with hardened NoC AXIS mesh (needs static rebuild).
set(EN_P2P 0 CACHE STRING "Enable inter-vFPGA AXI-Stream ring (only meaningful when N_REGIONS>1)")

# Route the per-vFPGA HOST DMA datapath over the hardened NoC instead of fabric SLLs.
# On the V80 (3-SLR SSIT), the shell (SLR0) <-> vFPGA (SLR1/SLR2) host streams cross
# the die as fabric Super-Long-Lines; that SLL budget caps the design at ~18-19 vFPGAs.
# With EN_HOST_NOC=1 the shell's per-vFPGA host AXIS is carried by xpm_nmu_strm/nsu_strm
# NoC endpoints (Network-3, reusing the EN_P2P hub-sharing primitives) so the crossing
# rides dedicated NoC silicon (~zero SLL) -> restores N=32. Phase 1 moves DATA streams;
# control/descriptor path stays in fabric (see docs/superpowers/plans/2026-09-18-host-vfpga-noc-datapath.md).
set(EN_HOST_NOC 0 CACHE STRING "Route host DMA streams over the hardened NoC (V80 only; scales past the ~19-vFPGA SLL ceiling)")

# Enable explicit floor-planning & reconfiguration of the shell.
# With a floorplan, it's possible to reuse an existing routed checkpoint of the static layer, as well as do run-time shell reconfiguration
# However, if disabled, it may be possible to achieve higher clock frequencies and better timing closure
# Additionally, on Versal devices, which do not support nested DFX, shell reconfiguration must be disabled if application-level reconfiguration (EN_PR=1) is enabled
set(EN_SHELL_PBLOCK 1 CACHE STRING "Enable shell pblock (floorplanning and reconfiguration)")

# V80: keep the CPM5 DMA soft shim and the static register slices it feeds in
# the clock-region row beside the CPM5 (hw/constraints/v80/dynamic/impl/
# v80_static_cpm_shim.xdc). Without it, a densely floorplanned shell can
# spread the shim until its internal paths miss the 333 MHz data clock.
# Applications inherit the setting from their shell.
set(EN_CPM_SHIM_PBLOCK 0 CACHE STRING "V80: place the CPM5 DMA soft shim beside the CPM5")

##
## CLOCKS
##
# Default system clock
set(ACLK_F 250 CACHE STRING "System clock frequency")

# Enable clock domain crossing for the network stack
set(EN_NCLK 1 CACHE STRING "Network clock crossing (250 MHz by default)")

# Target network clock crossing, if EN_NCLK=1
set(NCLK_F 250 CACHE STRING "Network clock frequency")

# Enable clock domain crossing for the user logic
set(EN_UCLK 0 CACHE STRING "User clock crossing (300 MHz by default)")

# Target user logic clock crossing, if EN_UCLK=1
set(UCLK_F 250 CACHE STRING "User clock frequency")

# Static layer clock frequency; only applicable to Versal devices,
# since it can be dynamically generated from the CIPS
# On UltraScale+ devices, it is always 250 MHz
# For PCIe Gen4x16 or Gen5x8, it's recommended to set it and ACLK_F to 400 MHz
set(SCLK_F 250 CACHE STRING "Static layer clock frequency")

# On Versal devices (V80), users can choose between PCIe Gen4x16 or Gen5x8
# Both offer the same theoretical throughput (32 GB/s), but can lead to different timing closure
# Additionally, using PCIe Gen5x8 leaves room for one more QDMA core at Gen5x8, therefore up to 64 Gb/s
set(PCIE_GEN 4 CACHE STRING "Versal PCIe configuration: Gen4x16 or Gen5x8")

# Enable the V80 R5-0 hardware-platform slice in the persistent static layer.
# This only exposes the processor and a bounded LPD scratch target; it does not
# register R5 as a logical co-processor provider.
set(EN_V80_R5_PLATFORM 0 CACHE STRING "Enable the V80 R5-0 static platform")
set(V80_R5_PROCESSOR "psv_cortexr5_0")
set(V80_R5_LPD_DATA_BITS 32)
set(V80_R5_LPD_CLOCK_HZ 33333333)
set(V80_R5_SCRATCH_BASE 2147483648) # 0x80000000
set(V80_R5_SCRATCH_BYTES 4096)
set(V80_R5_ATCM_BASE 0)
set(V80_R5_ATCM_BYTES 65536)
set(V80_R5_BTCM_BASE 131072) # 0x00020000
set(V80_R5_BTCM_BYTES 65536)

# Bind the V80 R5-0 platform to one processor-neutral logical port through the
# shell-resident bounded polling backend. Static and shell builds must enable
# this independently so their checkpoint boundary is identical.
set(EN_V80_R5_PROVIDER 0 CACHE STRING "Enable the V80 R5-0 co-processor provider")
set(V80_R5_PROVIDER_BASE 2147549184) # 0x80010000
set(V80_R5_PROVIDER_BYTES 65536)
set(V80_R5_PROVIDER_QUEUE_DEPTH 4 CACHE STRING "R5 provider receive/transmit queue depth")
set(V80_R5_PROVIDER_MAX_PACKET_BEATS 64 CACHE STRING "R5 provider maximum 512-bit packet beats")
set(V80_R5_PROVIDER_ENDPOINT_ID 1)
set(V80_R5_PROVIDER_RUNTIME_ABI "baremetal")
set(V80_R5_PROVIDER_FIRMWARE_ABI "coyote-r5-provider-mmio-v1")

# Direct R5 window onto the co-processor accelerator port (bypasses the provider mailbox).
# Page 0 holds the identity and scratch registers; page 1 maps the accelerator 1:1.
set(EN_RPU_DIRECT_CTRL 0 CACHE STRING "Enable the direct R5 control window onto the co-processor accelerator port")
set(V80_RPU_DIRECT_BASE 2147614720) # 0x80020000
set(V80_RPU_DIRECT_BYTES 8192)

# PL packet mover in the R5 provider: CIPS S_AXI_LPD lets the provider write received packets
# into, and read transmit packets from, R5_0 TCM or OCM.
set(EN_V80_R5_PROVIDER_MOVER 0 CACHE STRING "Enable the R5 provider packet mover into R5 TCM and OCM")

# Clock uncertainty for HLS synthesis; default 27% since HLS estimates can be different from the actual PnR
# Therefore, HLS synthesis should always be performed conservatively, with a higher clock uncertainty
set(HLS_CLOCK_UNCERTAINTY "27" CACHE STRING "HLS synthesis clock uncertainty [%]")

##
## DEBUG & SYSTEM
##
# Enable sysfs statistics in the driver
set(EN_STATS 1 CACHE STRING "Enable driver sysfs statistics")

# Enable AVX (for host CPUs which include AVX), enabling faste data transfer
set(EN_AVX 1 CACHE STRING "AVX environment")

# Enable writeback, for polling completions from the host CPU --- best NOT to change
set(EN_WB 1 CACHE STRING "Enable writeback")

set(STATIC_PROBE 1044942 CACHE STRING "Static probe ID")
set(SHELL_PROBE 1044942 CACHE STRING "Shell probe ID")

##
## VIVADO
##
# Number of cores to use for synthesis and implementation
set(COMP_CORES 8 CACHE STRING "Number of compilation cores")

# Run implementation with optimization, can help close timing but significantly longer compilation time
set(BUILD_OPT 0 CACHE STRING "Build optimizations (significantly longer compilation times)")

# Report timing closure by default; make negative setup/hold slack fatal only
# when explicitly enabled for immutable implementation validation.
set(EN_TIMING_CHECK 0 CACHE STRING "Generate routed timing reports")
set(REQUIRE_APPLICATION_PARTITION_LAYOUT OFF CACHE BOOL "Fail when linked application partition DFX checks report violations")
set(REQUIRE_PR_VERIFY OFF CACHE BOOL "Fail when native PR verification reports incompatibility or warnings")

# Application builds against a routed multi-region shell. Empty: implement every
# region against the locked shell (all regions are placed and routed again).
# Otherwise: a list of region indices (separated by ';' or ',') to implement.
# Every other region keeps the module, placement, and routing of the shell's
# routed configuration 0, locked, and only the listed regions' images are written.
set(APP_REBUILD_REGIONS "" CACHE STRING "Application regions to implement; empty implements all regions")
set(APP_WRITE_FULL_IMAGE OFF CACHE BOOL "Also write a full device image of each application configuration")

# Optional immutable physical phase invocation. These inputs are deliberately
# explicit so a package can reopen one predecessor DCP without falling back to
# synthesis or a later implementation phase.
set(IMMUTABLE_IMPLEMENTATION_STAGES OFF CACHE BOOL "Expose immutable implementation stage targets instead of legacy aggregate implementation targets")
set(VALIDATE_REGION_LAYOUT OFF CACHE BOOL "Validate native expanded V80 application-region layout after immutable link")
if(VALIDATE_REGION_LAYOUT)
    set(VALIDATE_REGION_LAYOUT 1)
else()
    set(VALIDATE_REGION_LAYOUT 0)
endif()
set(IMPLEMENTATION_PHASE "" CACHE STRING "Immutable implementation phase: opt, place, route, or validate")
set(IMPLEMENTATION_INPUT_DCP "" CACHE FILEPATH "Immutable implementation predecessor DCP")
set(IMPLEMENTATION_OUTPUT_DCP "" CACHE FILEPATH "Immutable implementation output DCP")
set(IMPLEMENTATION_COMPLETION_PATH "" CACHE FILEPATH "Immutable implementation completion marker")
set(IMPLEMENTATION_REPORT_DIR "" CACHE PATH "Immutable validation report directory")
set(IMPLEMENTATION_REPORT_SUFFIX "" CACHE STRING "Immutable validation report suffix")
set(IMPLEMENTATION_LABEL "routed_design" CACHE STRING "Immutable validation diagnostic label")
set(IMPLEMENTATION_DRC_NAME "implementation_bitstream_gate" CACHE STRING "Immutable validation DRC run name")
set(IMPLEMENTATION_VALIDATION_SUMMARY "" CACHE FILEPATH "Immutable validation machine-readable result")
set(IMPLEMENTATION_TELEMETRY_PATH "" CACHE FILEPATH "Immutable phase machine-readable physical observations")
set(IMPLEMENTATION_ENFORCE_TIMING 0 CACHE STRING "Fail immutable validation when timing closure is not met")
# Diagnostics only: accept a validated Versal image whose CPM DMA shim fails timing. The report
# and a warning are still written. Otherwise such an image is always rejected.
set(ALLOW_CPM_DMA_INTERFACE_TIMING_VIOLATION OFF CACHE BOOL "Diagnostics only: accept immutable validation with negative CPM DMA shim timing")
if(ALLOW_CPM_DMA_INTERFACE_TIMING_VIOLATION)
    set(ALLOW_CPM_DMA_INTERFACE_TIMING_VIOLATION 1)
else()
    set(ALLOW_CPM_DMA_INTERFACE_TIMING_VIOLATION 0)
endif()
set(IMPLEMENTATION_INCREMENTAL_MODE "none" CACHE STRING "Immutable implementation mode: none or reference")
set(IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP "" CACHE FILEPATH "Explicit U280 incremental reference DCP")
set(IMPLEMENTATION_OPT_DIRECTIVE "project" CACHE STRING "opt_design directive or project policy")
set(IMPLEMENTATION_PLACE_DIRECTIVE "project" CACHE STRING "place_design directive or project policy")
set(IMPLEMENTATION_PHYS_OPT_DIRECTIVE "project" CACHE STRING "pre-route phys_opt_design directive or project policy")
set(IMPLEMENTATION_ROUTE_DIRECTIVE "project" CACHE STRING "route_design directive or project policy")
set(IMPLEMENTATION_POST_ROUTE_PHYS_OPT_DIRECTIVE "project" CACHE STRING "post-route phys_opt_design directive or project policy")
set(IMPLEMENTATION_FINAL_ROUTE_DIRECTIVE "project" CACHE STRING "final reroute directive or project policy")
if(NOT IMPLEMENTATION_PHASE STREQUAL "" AND
   NOT IMPLEMENTATION_PHASE MATCHES "^(opt|place|route|validate|finalize)$")
    message(FATAL_ERROR "IMPLEMENTATION_PHASE must be empty, opt, place, route, validate, or finalize")
endif()
if(IMPLEMENTATION_PHASE MATCHES "^(opt|place|route|validate)$" AND
   (IMPLEMENTATION_INPUT_DCP STREQUAL "" OR
    IMPLEMENTATION_OUTPUT_DCP STREQUAL "" OR
    IMPLEMENTATION_COMPLETION_PATH STREQUAL ""))
    message(FATAL_ERROR "IMPLEMENTATION_PHASE requires explicit input, output, and completion paths")
endif()
if(IMPLEMENTATION_PHASE MATCHES "^(opt|place|route|validate)$" AND
   (IMPLEMENTATION_REPORT_DIR STREQUAL "" OR IMPLEMENTATION_TELEMETRY_PATH STREQUAL ""))
    message(FATAL_ERROR "immutable physical phases require IMPLEMENTATION_REPORT_DIR and IMPLEMENTATION_TELEMETRY_PATH")
endif()
if(IMPLEMENTATION_PHASE STREQUAL "validate" AND IMPLEMENTATION_VALIDATION_SUMMARY STREQUAL "")
    message(FATAL_ERROR "validate requires IMPLEMENTATION_VALIDATION_SUMMARY")
endif()
if(IMPLEMENTATION_PHASE MATCHES "^(opt|place|route|validate)$")
    foreach(_implementation_token IN ITEMS
        IMPLEMENTATION_PHASE IMPLEMENTATION_LABEL IMPLEMENTATION_DRC_NAME
        IMPLEMENTATION_ENFORCE_TIMING IMPLEMENTATION_INCREMENTAL_MODE
        IMPLEMENTATION_REPORT_SUFFIX IMPLEMENTATION_OPT_DIRECTIVE
        IMPLEMENTATION_PLACE_DIRECTIVE IMPLEMENTATION_PHYS_OPT_DIRECTIVE
        IMPLEMENTATION_ROUTE_DIRECTIVE IMPLEMENTATION_POST_ROUTE_PHYS_OPT_DIRECTIVE
        IMPLEMENTATION_FINAL_ROUTE_DIRECTIVE)
        if(NOT "${${_implementation_token}}" MATCHES "^[A-Za-z0-9_.:+-]*$")
            message(FATAL_ERROR "${_implementation_token} contains unsupported characters")
        endif()
    endforeach()
    if(NOT IMPLEMENTATION_ENFORCE_TIMING MATCHES "^(project|0|1)$")
        message(FATAL_ERROR "IMPLEMENTATION_ENFORCE_TIMING must be project, 0, or 1")
    endif()
    if(NOT IMPLEMENTATION_INCREMENTAL_MODE MATCHES "^(none|reference)$")
        message(FATAL_ERROR "IMPLEMENTATION_INCREMENTAL_MODE must be none or reference")
    endif()
    if(IMPLEMENTATION_INCREMENTAL_MODE STREQUAL "reference" AND NOT FPGA_ARCH STREQUAL "ultrascale_plus")
        message(FATAL_ERROR "Incremental implementation references are supported only for UltraScale+ targets")
    endif()
    if(IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP STREQUAL "" AND
       IMPLEMENTATION_INCREMENTAL_MODE STREQUAL "reference" AND
       IMPLEMENTATION_PHASE STREQUAL "opt")
        message(FATAL_ERROR "Incremental opt requires IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP")
    endif()
    if(NOT IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP STREQUAL "" AND
       (NOT IMPLEMENTATION_INCREMENTAL_MODE STREQUAL "reference" OR
        NOT IMPLEMENTATION_PHASE STREQUAL "opt"))
        message(FATAL_ERROR "IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP is valid only for incremental opt")
    endif()
    foreach(_implementation_path IN ITEMS
        IMPLEMENTATION_INPUT_DCP IMPLEMENTATION_OUTPUT_DCP
        IMPLEMENTATION_COMPLETION_PATH IMPLEMENTATION_REPORT_DIR
        IMPLEMENTATION_VALIDATION_SUMMARY IMPLEMENTATION_TELEMETRY_PATH
        IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP)
        if(NOT "${${_implementation_path}}" MATCHES "^[A-Za-z0-9_./:+-]*$")
            message(FATAL_ERROR "${_implementation_path} contains unsupported characters")
        endif()
    endforeach()
    set(_implementation_paths
        "${IMPLEMENTATION_INPUT_DCP}"
        "${IMPLEMENTATION_OUTPUT_DCP}"
        "${IMPLEMENTATION_COMPLETION_PATH}"
        "${IMPLEMENTATION_TELEMETRY_PATH}")
    if(NOT IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP STREQUAL "")
        list(APPEND _implementation_paths "${IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP}")
    endif()
    if(IMPLEMENTATION_PHASE STREQUAL "validate")
        list(APPEND _implementation_paths "${IMPLEMENTATION_VALIDATION_SUMMARY}")
    endif()
    list(LENGTH _implementation_paths _implementation_path_count)
    list(REMOVE_DUPLICATES _implementation_paths)
    list(LENGTH _implementation_paths _implementation_unique_path_count)
    if(NOT _implementation_path_count EQUAL _implementation_unique_path_count)
        message(FATAL_ERROR "Immutable implementation input, output, completion, telemetry, and validation-summary paths must be distinct")
    endif()
endif()

# Early predictive implementation-quality screening. The timing_oracle target
# links configuration 0, assesses the optimized design, and uses cheap placement
# only for candidates not rejected by the post-opt score.
set(TIMING_ORACLE_REJECT_RQA_BELOW 3 CACHE STRING "Reject timing-oracle candidates with a lower QoR Assessment score")
set(TIMING_ORACLE_PASS_RQA_AT_LEAST 4 CACHE STRING "Classify timing-oracle candidates at or above this QoR Assessment score as PASS")
set(TIMING_ORACLE_MAX_PATHS 100 CACHE STRING "Maximum paths requested from each QoR Assessment report")

# Fast, pre-placement evidence from the synthesized resident-shell checkpoint.
# Classification policy is intentionally applied outside Vivado so changing a
# threshold does not repeat synthesis or report collection.
set(SYNTHESIS_ANALYSIS_MAX_PATHS 100 CACHE STRING "Maximum setup and hold paths retained by synthesis analysis")
set(SYNTHESIS_ANALYSIS_MAX_FANOUT_NETS 100 CACHE STRING "Maximum high-fanout nets retained by synthesis analysis")

if(TIMING_ORACLE_REJECT_RQA_BELOW LESS 1 OR TIMING_ORACLE_REJECT_RQA_BELOW GREATER 5)
    message(FATAL_ERROR "TIMING_ORACLE_REJECT_RQA_BELOW must be between 1 and 5")
endif()
if(TIMING_ORACLE_PASS_RQA_AT_LEAST LESS TIMING_ORACLE_REJECT_RQA_BELOW OR TIMING_ORACLE_PASS_RQA_AT_LEAST GREATER 5)
    message(FATAL_ERROR "TIMING_ORACLE_PASS_RQA_AT_LEAST must be between TIMING_ORACLE_REJECT_RQA_BELOW and 5")
endif()
if(TIMING_ORACLE_MAX_PATHS LESS 1)
    message(FATAL_ERROR "TIMING_ORACLE_MAX_PATHS must be positive")
endif()
if(SYNTHESIS_ANALYSIS_MAX_PATHS LESS 1)
    message(FATAL_ERROR "SYNTHESIS_ANALYSIS_MAX_PATHS must be positive")
endif()
if(SYNTHESIS_ANALYSIS_MAX_FANOUT_NETS LESS 1)
    message(FATAL_ERROR "SYNTHESIS_ANALYSIS_MAX_FANOUT_NETS must be positive")
endif()

##
## DESIGN CHECKPOINTS
##

# Path to static layer checkpoint, routed and locked
# Coyote provides static layer checkpoints for Alveo U55C, U280, U250, U200 clocked at 250MHz
# Since the static layer never changes, a checkpoint is used for faster Place-and-Route
# Users are free to provide their own via this variable, or, rebuild the static part using BUILD_STATIC = 1
set(STATIC_PATH "${CYT_DIR}/hw/checkpoints" CACHE STRING "Static layer checkpoint")

# Path to a routed and locked shell checkpoint, used for linking an app against it (BUILD_APP = 1)
set(SHELL_PATH "0" CACHE STRING "External shell checkpoint")

##
## ADVANCED
##

# Number of outstanding transactions
# NOTE: If changing the default value and using a QDMA-based platform, 
# the driver must be recompiled, so that QDMA_N_ACTIVE_QUEUES (in driver/include/coyote_defs.h) >= 3 * N_OUTSANDING
set(N_OUTSTANDING 8 CACHE STRING "Number of supported outstanding transactions")

# Varios variables related to pipeline stages
# Each of the following controls the number of register stages in more congested areas of design
# Usually, the default values work just fine; only tweak if facing timing closure issues
set(NR_ST_S0 2 CACHE STRING "Static host stage 0")
set(NR_ST_S1 2 CACHE STRING "Static host stage 1")
set(NR_SH_S0 3 CACHE STRING "Shell host stage 0")
set(NR_SH_S1 2 CACHE STRING "Shell host stage 1")
set(NR_DH_S0 3 CACHE STRING "Dynamic host stage 0")
set(NR_DH_S1 3 CACHE STRING "Dynamic host stage 1")
set(NR_DC_S0 3 CACHE STRING "Dynamic card stage 0")
set(NR_DC_S1 3 CACHE STRING "Dynamic card stage 1")
set(NR_DN_S0 3 CACHE STRING "Dynamic net stage 0")
set(NR_DN_S1 3 CACHE STRING "Dynamic net stage 1")
set(NR_N_S0 6 CACHE STRING "Network stage 0")
set(NR_N_S1 4 CACHE STRING "Network stage 1")
set(NR_N_S2 5 CACHE STRING "Network stage 2")
set(NR_CC 4 CACHE STRING "Static dynamic cc")
set(NR_SD 3 CACHE STRING "Static decouple reg")
set(NR_DD 3 CACHE STRING "Dynamic decouple reg")
set(NR_PR 4 CACHE STRING "PR reg")
set(NR_NST 4 CACHE STRING "Network stats")
set(NR_HST 4 CACHE STRING "Host DMA stats")

##
## LEGACY VARIABLES
##
set(NR_E_S0 3 CACHE STRING "Enzian stage 0")
set(NR_E_S1 2 CACHE STRING "Enzian stage 1")
set(NET_DROP 0 CACHE STRING "Network dropper")
set(EN_XTERM 1 CACHE STRING "Terminal prints")

##
## DON'T TOUCH; COYOTE INTERNAL
##
set(LOAD_APPS 0 CACHE STRING "Load external apps")

# One optional, out-of-tree service can be resident in the dynamic layer.
# Source paths remain build-only; scalar identity and interface metadata are
# exported with a routed shell for later BUILD_APP invocations.
set(COYOTE_APP_INTERFACE_VERSION 1)
set(COYOTE_AXI_DATA_BITS 512)
set(EXTERNAL_DYNAMIC_SERVICE_INTERFACE_VERSION 1)
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_INTERFACE_VERSION 1)
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_BASE 4096)
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_BYTES 4096)
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_ADDR_BITS 12)
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_DATA_BITS 64)
set(EN_EXTERNAL_DYNAMIC_SERVICE 0)
set(EN_EXTERNAL_DYNAMIC_SERVICE_CONTROL 0)
set(EN_EXTERNAL_DYNAMIC_SERVICE_SLOT_STATUS 0)
set(EN_EXTERNAL_DYNAMIC_SERVICE_PEER_ENDPOINTS 0)
# Peer link contract exported with the shell. The interface version is the
# layout of coyote_peer_pkg (hw/hdl/peer/peer_pkg.sv); the wire contract names
# the on-cable framing, flow control, integrity check and byte mapping.
set(COYOTE_PEER_INTERFACE_VERSION 2)
set(N_PEER_LINKS 1)
set(PEER_CONNECTOR "none")
set(PEER_FLOW_CONTROL_MODE "none")
set(PEER_WIRE_CONTRACT "none")
set(EXTERNAL_DYNAMIC_SERVICE_REGISTERED 0)
set(EXTERNAL_DYNAMIC_SERVICE_NAME "none")
set(EXTERNAL_DYNAMIC_SERVICE_TOP "none")
set(EXTERNAL_DYNAMIC_SERVICE_ABI "none")
set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_ABI "none")
set(EXTERNAL_DYNAMIC_SERVICE_SOURCES "")
set(EXTERNAL_DYNAMIC_SERVICE_INCLUDE_DIRS "")
set(EXTERNAL_DYNAMIC_SERVICE_INIT_TCL "")
set(APPLICATION_SOURCE_DIRS "")
set(COYOTE_HLS_REQUIRED 0)

# Processor-neutral co-processor application interface. These dimensions form
# one shell/application compatibility contract and remain independent of any
# physical R5/A72 provider backend.
set(COPROCESSOR_INTERFACE_PRESENT 0)
set(COPROCESSOR_INTERFACE_VERSION 1)
set(COPROCESSOR_STREAM_ABI 1)
set(COPROCESSOR_STREAM_DATA_BITS 512)
set(COPROCESSOR_STREAM_ID_BITS 6)
set(COPROCESSOR_MAX_PACKET_BYTES 4096)
set(COPROCESSOR_MMIO_ABI 1)
set(COPROCESSOR_MMIO_ADDR_BITS 12)
set(COPROCESSOR_MMIO_DATA_BITS 64)
set(COPROCESSOR_BINDING_GENERATION_BITS 32)
set(COPROCESSOR_PROVIDER_COUNT 0)
set(COPROCESSOR_PROVIDER_DESCRIPTORS "")
set(COPROCESSOR_PROVIDER_TOPS "")
set(COPROCESSOR_PROVIDER_SOURCES "")
set(COPROCESSOR_PROVIDER_INCLUDE_DIRS "")
set(COPROCESSOR_PROVIDER_INIT_TCL "")

############################################
##        SOFTWARE DEPENDENCIES           ##
############################################
find_package(Vivado REQUIRED)
if (NOT VIVADO_FOUND)
   message(FATAL_ERROR "Vivado not found.")
endif()

############################################
##               MACROS                   ##
############################################

function(period_calc expr out)
    execute_process(COMMAND awk "BEGIN {printf ${expr}}" OUTPUT_VARIABLE __out)
    set(${out} ${__out} PARENT_SCOPE)
endfunction()

# Convert paths to a Tcl list whose elements remain intact in generated scripts.
function(_coyote_paths_to_tcl out_var)
    set(result "")
    foreach(path IN LISTS ARGN)
        string(REPLACE "\\" "\\\\" escaped "${path}")
        string(REPLACE "\"" "\\\"" escaped "${escaped}")
        string(REPLACE "$" "\\$" escaped "${escaped}")
        string(REPLACE "[" "\\[" escaped "${escaped}")
        string(REPLACE "]" "\\]" escaped "${escaped}")
        set(result "${result} \"${escaped}\"")
    endforeach()
    set(${out_var} "${result}" PARENT_SCOPE)
endfunction()

# Resolve files now so generated build rules depend on the physical inputs they
# actually consume. Directories are expanded recursively; absent optional paths
# (for example FPLAN_PATH=0) contribute no dependency.
function(_coyote_collect_files out_var)
    set(result "")
    foreach(path IN LISTS ARGN)
        if(IS_DIRECTORY "${path}")
            file(GLOB_RECURSE path_entries LIST_DIRECTORIES true "${path}/*")
            list(APPEND result "${path}" ${path_entries})
        elseif(EXISTS "${path}" AND NOT IS_DIRECTORY "${path}")
            list(APPEND result "${path}")
        endif()
    endforeach()
    list(REMOVE_DUPLICATES result)
    set(${out_var} "${result}" PARENT_SCOPE)
endfunction()

# A user HLS kernel is represented by a directory below <app>/hls. Empty HLS
# directories do not request a tool because comp_hls.tcl would have no work.
function(_coyote_source_requires_hls out_var source_dir)
    set(required 0)
    if(IS_DIRECTORY "${source_dir}/hls")
        file(GLOB hls_entries LIST_DIRECTORIES true "${source_dir}/hls/*")
        foreach(entry IN LISTS hls_entries)
            if(IS_DIRECTORY "${entry}")
                set(required 1)
                break()
            endif()
        endforeach()
    endif()
    set(${out_var} ${required} PARENT_SCOPE)
endfunction()

# Register one optional out-of-tree service in the dynamic layer. Relative paths
# are resolved at the call site so Nix store paths and source overlays work alike.
function(register_dynamic_service)
    if(BUILD_APP)
        message(FATAL_ERROR "register_dynamic_service() is only valid for shell/static builds; BUILD_APP imports service metadata from SHELL_PATH")
    endif()
    if(EN_EXTERNAL_DYNAMIC_SERVICE)
        message(FATAL_ERROR "Only one external dynamic service can be registered")
    endif()

    cmake_parse_arguments(
        "SERVICE"
        "SLOT_STATUS;PEER_ENDPOINTS"
        "NAME;TOP;ABI;CONTROL_ABI;INIT_TCL"
        "SOURCES;INCLUDE_DIRS"
        ${ARGN}
    )

    if(SERVICE_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unknown register_dynamic_service() arguments: ${SERVICE_UNPARSED_ARGUMENTS}")
    endif()
    foreach(required NAME TOP ABI)
        if(NOT DEFINED SERVICE_${required} OR SERVICE_${required} STREQUAL "")
            message(FATAL_ERROR "register_dynamic_service() requires ${required}")
        endif()
    endforeach()
    if(NOT SERVICE_SOURCES)
        message(FATAL_ERROR "register_dynamic_service() requires at least one RTL source")
    endif()

    if(NOT SERVICE_NAME MATCHES "^[A-Za-z0-9][A-Za-z0-9_.+-]*$")
        message(FATAL_ERROR "Dynamic service NAME must contain only letters, digits, '.', '_', '+', or '-'")
    endif()
    if(NOT SERVICE_TOP MATCHES "^[A-Za-z_][A-Za-z0-9_]*$")
        # Keep the identifier safe for both generated SystemVerilog and the
        # scalar Tcl configuration consumed by write_hdl.py.
        message(FATAL_ERROR "Dynamic service TOP must be a simple SystemVerilog module identifier")
    endif()
    if(NOT SERVICE_ABI MATCHES "^[A-Za-z0-9][A-Za-z0-9_.+-]*$")
        message(FATAL_ERROR "Dynamic service ABI must contain only letters, digits, '.', '_', '+', or '-'")
    endif()
    if(DEFINED SERVICE_CONTROL_ABI AND NOT SERVICE_CONTROL_ABI STREQUAL "" AND
       NOT SERVICE_CONTROL_ABI MATCHES "^[A-Za-z0-9][A-Za-z0-9_.+-]*$")
        message(FATAL_ERROR "Dynamic service CONTROL_ABI must contain only letters, digits, '.', '_', '+', or '-'")
    endif()

    set(normalized_sources "")
    foreach(path IN LISTS SERVICE_SOURCES)
        get_filename_component(path_abs "${path}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT EXISTS "${path_abs}" OR IS_DIRECTORY "${path_abs}")
            message(FATAL_ERROR "Dynamic service RTL source does not exist or is not a file: ${path_abs}")
        endif()
        list(APPEND normalized_sources "${path_abs}")
    endforeach()
    list(REMOVE_DUPLICATES normalized_sources)

    set(normalized_include_dirs "")
    foreach(path IN LISTS SERVICE_INCLUDE_DIRS)
        get_filename_component(path_abs "${path}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT IS_DIRECTORY "${path_abs}")
            message(FATAL_ERROR "Dynamic service include directory does not exist: ${path_abs}")
        endif()
        list(APPEND normalized_include_dirs "${path_abs}")
    endforeach()
    list(REMOVE_DUPLICATES normalized_include_dirs)

    set(init_tcl "")
    if(DEFINED SERVICE_INIT_TCL AND NOT SERVICE_INIT_TCL STREQUAL "")
        get_filename_component(init_tcl "${SERVICE_INIT_TCL}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT EXISTS "${init_tcl}" OR IS_DIRECTORY "${init_tcl}")
            message(FATAL_ERROR "Dynamic service INIT_TCL does not exist or is not a file: ${init_tcl}")
        endif()
    endif()

    set(control_enabled 0)
    set(control_abi "none")
    set(slot_status_enabled 0)
    if(DEFINED SERVICE_CONTROL_ABI AND NOT SERVICE_CONTROL_ABI STREQUAL "")
        set(control_enabled 1)
        set(control_abi "${SERVICE_CONTROL_ABI}")
    endif()
    if(SERVICE_SLOT_STATUS)
        set(slot_status_enabled 1)
    endif()
    set(peer_endpoints_enabled 0)
    if(SERVICE_PEER_ENDPOINTS)
        set(peer_endpoints_enabled 1)
    endif()

    set(EN_EXTERNAL_DYNAMIC_SERVICE 1 PARENT_SCOPE)
    set(EN_EXTERNAL_DYNAMIC_SERVICE_PEER_ENDPOINTS ${peer_endpoints_enabled} PARENT_SCOPE)
    set(EN_EXTERNAL_DYNAMIC_SERVICE_CONTROL ${control_enabled} PARENT_SCOPE)
    set(EN_EXTERNAL_DYNAMIC_SERVICE_SLOT_STATUS ${slot_status_enabled} PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_REGISTERED 1 PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_NAME "${SERVICE_NAME}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_TOP "${SERVICE_TOP}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_ABI "${SERVICE_ABI}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_CONTROL_ABI "${control_abi}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_SOURCES "${normalized_sources}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_INCLUDE_DIRS "${normalized_include_dirs}" PARENT_SCOPE)
    set(EXTERNAL_DYNAMIC_SERVICE_INIT_TCL "${init_tcl}" PARENT_SCOPE)

    if(control_enabled)
        set(service_description "ABI ${SERVICE_ABI}, control ABI ${control_abi}")
    else()
        set(service_description "ABI ${SERVICE_ABI}, stream-only")
    endif()
    if(SERVICE_SLOT_STATUS)
        set(service_description "${service_description}, slot status")
    endif()
    if(SERVICE_PEER_ENDPOINTS)
        set(service_description "${service_description}, peer endpoints")
    endif()
    message("** External dynamic service ${SERVICE_NAME} (${service_description})")
endfunction()

# Register a physical provider implementation without changing the logical
# application interface. Provider-free configurations are valid and exercise
# deterministic unbound behavior without a physical hard CPU.
function(register_coprocessor_provider)
    if(BUILD_APP)
        message(FATAL_ERROR "register_coprocessor_provider() is only valid for shell/static builds")
    endif()

    cmake_parse_arguments(
        "PROVIDER"
        ""
        "NAME;TOP;ENDPOINT_ID;PROCESSOR_CLASS;RUNTIME_ABI;FIRMWARE_ABI;STREAM_ABI;MMIO_ABI;CAPACITY;TIMING_NS;INIT_TCL"
        "SOURCES;INCLUDE_DIRS"
        ${ARGN}
    )
    if(PROVIDER_UNPARSED_ARGUMENTS)
        message(FATAL_ERROR "Unknown register_coprocessor_provider() arguments: ${PROVIDER_UNPARSED_ARGUMENTS}")
    endif()
    foreach(required NAME TOP ENDPOINT_ID PROCESSOR_CLASS RUNTIME_ABI FIRMWARE_ABI STREAM_ABI MMIO_ABI)
        if(NOT DEFINED PROVIDER_${required} OR PROVIDER_${required} STREQUAL "")
            message(FATAL_ERROR "register_coprocessor_provider() requires ${required}")
        endif()
    endforeach()
    foreach(token NAME PROCESSOR_CLASS RUNTIME_ABI FIRMWARE_ABI)
        if(NOT PROVIDER_${token} MATCHES "^[A-Za-z0-9][A-Za-z0-9_.+-]*$")
            message(FATAL_ERROR "Co-processor provider ${token} contains unsupported characters")
        endif()
    endforeach()
    if(NOT PROVIDER_TOP MATCHES "^[A-Za-z_][A-Za-z0-9_]*$")
        message(FATAL_ERROR "Co-processor provider TOP must be a simple SystemVerilog module identifier")
    endif()
    foreach(numeric ENDPOINT_ID STREAM_ABI MMIO_ABI)
        if(NOT PROVIDER_${numeric} MATCHES "^[1-9][0-9]*$")
            message(FATAL_ERROR "Co-processor provider ${numeric} must be a positive integer")
        endif()
    endforeach()

    if(PROVIDER_ENDPOINT_ID GREATER 65535)
        message(FATAL_ERROR "Co-processor provider ENDPOINT_ID must fit the 16-bit public contract")
    endif()
    if(NOT DEFINED PROVIDER_CAPACITY OR PROVIDER_CAPACITY STREQUAL "")
        set(PROVIDER_CAPACITY 1)
    endif()
    if(NOT DEFINED PROVIDER_TIMING_NS OR PROVIDER_TIMING_NS STREQUAL "")
        set(PROVIDER_TIMING_NS 0)
    endif()
    foreach(numeric CAPACITY TIMING_NS)
        if(NOT PROVIDER_${numeric} MATCHES "^[0-9]+$")
            message(FATAL_ERROR "Co-processor provider ${numeric} must be a nonnegative integer")
        endif()
    endforeach()
    if(NOT PROVIDER_CAPACITY EQUAL 1)
        message(FATAL_ERROR "Initial co-processor providers are exclusive and require CAPACITY 1")
    endif()

    if(COPROCESSOR_PROVIDER_DESCRIPTORS MATCHES "(^|;)${PROVIDER_ENDPOINT_ID}\\|")
        message(FATAL_ERROR "Duplicate co-processor provider endpoint ID ${PROVIDER_ENDPOINT_ID}")
    endif()

    set(normalized_sources "")
    foreach(path IN LISTS PROVIDER_SOURCES)
        get_filename_component(path_abs "${path}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT EXISTS "${path_abs}" OR IS_DIRECTORY "${path_abs}")
            message(FATAL_ERROR "Co-processor provider RTL source does not exist: ${path_abs}")
        endif()
        list(APPEND normalized_sources "${path_abs}")
    endforeach()
    list(REMOVE_DUPLICATES normalized_sources)

    set(normalized_include_dirs "")
    foreach(path IN LISTS PROVIDER_INCLUDE_DIRS)
        get_filename_component(path_abs "${path}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT IS_DIRECTORY "${path_abs}")
            message(FATAL_ERROR "Co-processor provider include directory does not exist: ${path_abs}")
        endif()
        list(APPEND normalized_include_dirs "${path_abs}")
    endforeach()
    list(REMOVE_DUPLICATES normalized_include_dirs)

    set(init_tcl "")
    if(DEFINED PROVIDER_INIT_TCL AND NOT PROVIDER_INIT_TCL STREQUAL "")
        get_filename_component(init_tcl "${PROVIDER_INIT_TCL}" ABSOLUTE BASE_DIR "${CMAKE_CURRENT_SOURCE_DIR}")
        if(NOT EXISTS "${init_tcl}" OR IS_DIRECTORY "${init_tcl}")
            message(FATAL_ERROR "Co-processor provider INIT_TCL does not exist: ${init_tcl}")
        endif()
    endif()

    set(descriptor "${PROVIDER_ENDPOINT_ID}|${PROVIDER_NAME}|${PROVIDER_PROCESSOR_CLASS}|${PROVIDER_RUNTIME_ABI}|${PROVIDER_FIRMWARE_ABI}|${PROVIDER_STREAM_ABI}|${PROVIDER_MMIO_ABI}|1|${PROVIDER_CAPACITY}|${PROVIDER_TIMING_NS}")
    set(descriptors ${COPROCESSOR_PROVIDER_DESCRIPTORS})
    list(APPEND descriptors "${descriptor}")
    set(tops ${COPROCESSOR_PROVIDER_TOPS})
    list(APPEND tops "${PROVIDER_TOP}")
    set(sources ${COPROCESSOR_PROVIDER_SOURCES})
    list(APPEND sources ${normalized_sources})
    list(REMOVE_DUPLICATES sources)
    set(include_dirs ${COPROCESSOR_PROVIDER_INCLUDE_DIRS})
    list(APPEND include_dirs ${normalized_include_dirs})
    list(REMOVE_DUPLICATES include_dirs)
    set(init_scripts ${COPROCESSOR_PROVIDER_INIT_TCL})
    if(NOT init_tcl STREQUAL "")
        list(APPEND init_scripts "${init_tcl}")
    endif()
    list(REMOVE_DUPLICATES init_scripts)
    math(EXPR provider_count "${COPROCESSOR_PROVIDER_COUNT} + 1")

    set(COPROCESSOR_PROVIDER_COUNT ${provider_count} PARENT_SCOPE)
    set(COPROCESSOR_PROVIDER_DESCRIPTORS "${descriptors}" PARENT_SCOPE)
    set(COPROCESSOR_PROVIDER_TOPS "${tops}" PARENT_SCOPE)
    set(COPROCESSOR_PROVIDER_SOURCES "${sources}" PARENT_SCOPE)
    set(COPROCESSOR_PROVIDER_INCLUDE_DIRS "${include_dirs}" PARENT_SCOPE)
    set(COPROCESSOR_PROVIDER_INIT_TCL "${init_scripts}" PARENT_SCOPE)
    message("** Co-processor provider ${PROVIDER_NAME} (endpoint ${PROVIDER_ENDPOINT_ID}, class ${PROVIDER_PROCESSOR_CLASS})")
endfunction()

macro(_validate_coprocessor_interface)
    if(NOT N_COPROCESSOR_PORTS MATCHES "^[0-9]+$")
        message(FATAL_ERROR "N_COPROCESSOR_PORTS must be a nonnegative integer")
    endif()
    if(N_COPROCESSOR_PORTS GREATER 8)
        message(FATAL_ERROR "At most eight logical co-processor ports are supported")
    endif()
    if(COPROCESSOR_PROVIDER_COUNT GREATER 0 AND N_COPROCESSOR_PORTS EQUAL 0)
        message(FATAL_ERROR "Physical co-processor providers require at least one logical port")
    endif()
    if(N_COPROCESSOR_PORTS GREATER 0)
        if((BUILD_SHELL OR BUILD_STATIC) AND NOT BUILD_APP)
            set(COPROCESSOR_INTERFACE_PRESENT 1)
        endif()
        foreach(abi COPROCESSOR_STREAM_ABI COPROCESSOR_MMIO_ABI)
            if(NOT ${abi} MATCHES "^[1-9][0-9]*$")
                message(FATAL_ERROR "${abi} must be a positive integer")
            endif()
        endforeach()
        if(NOT COPROCESSOR_INTERFACE_PRESENT EQUAL 1)
            message(FATAL_ERROR "Enabled logical co-processor ports require a complete exported interface contract")
        endif()
        if(NOT COPROCESSOR_INTERFACE_VERSION EQUAL 1 OR
           NOT COPROCESSOR_STREAM_DATA_BITS EQUAL 512 OR
           NOT COPROCESSOR_STREAM_ID_BITS EQUAL 6 OR
           NOT COPROCESSOR_MAX_PACKET_BYTES EQUAL 4096 OR
           NOT COPROCESSOR_MMIO_ADDR_BITS EQUAL 12 OR
           NOT COPROCESSOR_MMIO_DATA_BITS EQUAL 64 OR
           NOT COPROCESSOR_BINDING_GENERATION_BITS EQUAL 32)
            message(FATAL_ERROR "Unsupported logical co-processor interface dimensions")
        endif()
    endif()
endmacro()

macro(_validate_external_dynamic_service)
    if(EN_EXTERNAL_DYNAMIC_SERVICE_SLOT_STATUS AND NOT EN_EXTERNAL_DYNAMIC_SERVICE)
        message(FATAL_ERROR "External dynamic service slot status requires an external dynamic service")
    endif()
    if(EN_EXTERNAL_DYNAMIC_SERVICE_CONTROL AND NOT EN_EXTERNAL_DYNAMIC_SERVICE)
        message(FATAL_ERROR "External dynamic service control requires an external dynamic service")
    endif()
    if(EN_EXTERNAL_DYNAMIC_SERVICE_CONTROL)
        foreach(required EXTERNAL_DYNAMIC_SERVICE_CONTROL_ABI EXTERNAL_DYNAMIC_SERVICE_CONTROL_INTERFACE_VERSION EXTERNAL_DYNAMIC_SERVICE_CONTROL_BASE EXTERNAL_DYNAMIC_SERVICE_CONTROL_BYTES EXTERNAL_DYNAMIC_SERVICE_CONTROL_ADDR_BITS EXTERNAL_DYNAMIC_SERVICE_CONTROL_DATA_BITS)
            if(NOT DEFINED ${required} OR "${${required}}" STREQUAL "")
                message(FATAL_ERROR "External dynamic service control is missing ${required}")
            endif()
        endforeach()
        if(EXTERNAL_DYNAMIC_SERVICE_CONTROL_ABI STREQUAL "none")
            message(FATAL_ERROR "External dynamic service control requires a non-empty CONTROL_ABI")
        endif()
        if(NOT EXTERNAL_DYNAMIC_SERVICE_CONTROL_INTERFACE_VERSION EQUAL 1 OR
           NOT EXTERNAL_DYNAMIC_SERVICE_CONTROL_BASE EQUAL 4096 OR
           NOT EXTERNAL_DYNAMIC_SERVICE_CONTROL_BYTES EQUAL 4096 OR
           NOT EXTERNAL_DYNAMIC_SERVICE_CONTROL_ADDR_BITS EQUAL 12 OR
           NOT EXTERNAL_DYNAMIC_SERVICE_CONTROL_DATA_BITS EQUAL 64)
            message(FATAL_ERROR "Unsupported external dynamic service control interface dimensions")
        endif()
    endif()

    if(EN_USER_HOST_FORWARD AND
       (NOT EN_EXTERNAL_DYNAMIC_SERVICE OR NOT EN_STRM OR NOT N_STRM_AXI EQUAL 1))
        message(FATAL_ERROR "EN_USER_HOST_FORWARD requires an external dynamic service, EN_STRM=1 and N_STRM_AXI=1")
    endif()

    if(EN_EXTERNAL_DYNAMIC_SERVICE)
        if(NOT EN_STRM)
            message(FATAL_ERROR "External dynamic services require EN_STRM=1")
        endif()
        if((BUILD_SHELL OR BUILD_STATIC) AND NOT EXTERNAL_DYNAMIC_SERVICE_REGISTERED)
            message(FATAL_ERROR "External dynamic services must be configured with register_dynamic_service()")
        endif()
    endif()

    if(SIM_EXTERNAL_DYNAMIC_SERVICE)
        if(BUILD_APP)
            message(FATAL_ERROR "Service-aware simulation must be created with the shell/static build that owns the service sources")
        endif()
        if(NOT EN_EXTERNAL_DYNAMIC_SERVICE OR NOT EXTERNAL_DYNAMIC_SERVICE_REGISTERED)
            message(FATAL_ERROR "SIM_EXTERNAL_DYNAMIC_SERVICE requires a registered external dynamic service")
        endif()
        if(NOT N_STRM_AXI EQUAL 1)
            message(FATAL_ERROR "Service-aware integration simulation currently supports N_STRM_AXI=1")
        endif()
    endif()
endmacro()

# Normalizes APP_REBUILD_REGIONS into a sorted, space-separated index list
# (APP_REBUILD_REGIONS_TCL). Requires the region
# count of the shell, so it runs after the shell export is loaded.
macro(_validate_application_rebuild_regions)
    set(APP_REBUILD_REGIONS_TCL "")
    if(NOT "${APP_REBUILD_REGIONS}" STREQUAL "")
        if(NOT BUILD_APP OR NOT EN_PR OR NOT FPGA_ARCH STREQUAL "versal")
            message(FATAL_ERROR "APP_REBUILD_REGIONS is supported only for Versal BUILD_APP=1 EN_PR=1 builds")
        endif()
        if(NOT N_CONFIG EQUAL 1)
            message(FATAL_ERROR "APP_REBUILD_REGIONS requires exactly one application configuration")
        endif()
        string(REPLACE "," ";" _rebuild_regions "${APP_REBUILD_REGIONS}")
        string(REPLACE " " ";" _rebuild_regions "${_rebuild_regions}")
        list(REMOVE_ITEM _rebuild_regions "")
        set(_rebuild_checked "")
        foreach(_region IN LISTS _rebuild_regions)
            if(NOT _region MATCHES "^(0|[1-9][0-9]*)$" OR NOT _region LESS N_REGIONS)
                message(FATAL_ERROR "APP_REBUILD_REGIONS entry '${_region}' is not a region index below N_REGIONS=${N_REGIONS}")
            endif()
            if(_region IN_LIST _rebuild_checked)
                message(FATAL_ERROR "APP_REBUILD_REGIONS lists region ${_region} more than once")
            endif()
            list(APPEND _rebuild_checked "${_region}")
        endforeach()
        if(_rebuild_checked STREQUAL "")
            message(FATAL_ERROR "APP_REBUILD_REGIONS must list at least one region")
        endif()
        list(SORT _rebuild_checked COMPARE NATURAL)
        string(REPLACE ";" " " APP_REBUILD_REGIONS_TCL "${_rebuild_checked}")
    endif()
    if(APP_WRITE_FULL_IMAGE)
        if(NOT BUILD_APP OR NOT EN_PR OR NOT FPGA_ARCH STREQUAL "versal")
            message(FATAL_ERROR "APP_WRITE_FULL_IMAGE is supported only for Versal BUILD_APP=1 EN_PR=1 builds")
        endif()
        set(APP_WRITE_FULL_IMAGE 1)
    else()
        set(APP_WRITE_FULL_IMAGE 0)
    endif()
endmacro()

function(_validate_packetization_sizes)
    foreach(P PMTU_HOST PMTU_CARD PMTU_RDMA PMTU_TCP)
        set(V "${${P}}")
        if(NOT V MATCHES "^[0-9]+$" OR V LESS 64 OR V GREATER 32768)
            message(FATAL_ERROR "${P}=${V} must be a power of 2 between 64 and 32768.")
        endif()
        math(EXPR POW2 "${V} & (${V} - 1)")
        if(NOT POW2 EQUAL 0)
            message(FATAL_ERROR "${P}=${V} must be a power of 2 between 64 and 32768.")
        endif()
    endforeach()
    if(PMTU_RDMA GREATER 4096)
        message(FATAL_ERROR "PMTU_RDMA=${PMTU_RDMA} must not exceed 4096.")
    endif()
endfunction()

# Performs base validation checks of configured parmeters and sets the other params
macro(validation_checks_hw)
    if(NOT DEFINED CYT_DIR)
        message(FATAL_ERROR "Coyote directory not set.")
    endif()

    # CPM streaming packets, including all bypass descriptors, must stay below
    # 64 KiB. Host transfers are packetized upstream; do not confuse transfer
    # length with this per-packet configuration limit.
    if(FDEV_NAME STREQUAL "v80" AND EN_STRM AND NOT BUILD_APP AND NOT PMTU_BYTES EQUAL -1)
        if(NOT "${PMTU_BYTES}" MATCHES "^[1-9][0-9]*$" OR PMTU_BYTES GREATER 65535)
            message(FATAL_ERROR "V80 host-stream PMTU_BYTES must be an integer from 1 to 65535; larger host transfers are packetized upstream")
        endif()
    endif()

    # On UltraScale+ devices, Coyote floorplans the shell and the static layer
    # Since the static layer rerely changes, a routed and locked checkpoint is provided
    # However, for Versal devices Coyote doesn't yet provide this feature, therefore it
    # always re-synthesizes the static layer.
    set(NN 0)
    if(BUILD_STATIC)
        message("** Static design flow")
        MATH(EXPR NN "${NN}+1")
    endif()
    if(BUILD_SHELL)
        message("** Shell design flow")
        MATH(EXPR NN "${NN}+1")
    endif()
    if(BUILD_APP)
        message("** App design flow")
        MATH(EXPR NN "${NN}+1")
    endif()

    if(NOT NN EQUAL 1)
        message(FATAL_ERROR "Choose one build flow.")
    endif()

    if(NOT EN_V80_R5_PLATFORM MATCHES "^[01]$")
        message(FATAL_ERROR "EN_V80_R5_PLATFORM must be 0 or 1")
    endif()
    if(EN_V80_R5_PLATFORM)
        if(NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "The R5 hardware platform is available only on V80")
        endif()
        if(NOT BUILD_STATIC)
            message(FATAL_ERROR "The R5 hardware platform changes CIPS and requires BUILD_STATIC=1")
        endif()
        if(EN_PR)
            message(FATAL_ERROR "Static R5 platform builds do not support EN_PR=1")
        endif()
    endif()

    # Applications take the shell's choice from its export below.
    if(NOT BUILD_APP)
        if(NOT EN_CPM_SHIM_PBLOCK MATCHES "^[01]$")
            message(FATAL_ERROR "EN_CPM_SHIM_PBLOCK must be 0 or 1")
        endif()
        if(EN_CPM_SHIM_PBLOCK AND NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_CPM_SHIM_PBLOCK is available only on V80")
        endif()
    endif()

    if(NOT EN_V80_R5_PROVIDER MATCHES "^[01]$")
        message(FATAL_ERROR "EN_V80_R5_PROVIDER must be 0 or 1")
    endif()
    if(EN_V80_R5_PROVIDER)
        if(NOT V80_R5_PROVIDER_QUEUE_DEPTH MATCHES "^[1-9][0-9]*$" OR
           V80_R5_PROVIDER_QUEUE_DEPTH GREATER 255 OR
           NOT V80_R5_PROVIDER_MAX_PACKET_BEATS MATCHES "^[1-9][0-9]*$" OR
           V80_R5_PROVIDER_MAX_PACKET_BEATS GREATER 64)
            message(FATAL_ERROR "R5 provider requires queue depth 1..255 and maximum packet beats 1..64")
        endif()
        if(NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "The R5 co-processor provider is available only on V80")
        endif()
        if(BUILD_APP)
            message(FATAL_ERROR "Applications request logical co-processor ports; EN_V80_R5_PROVIDER belongs to static/shell builds")
        endif()
        if(BUILD_STATIC AND NOT EN_V80_R5_PLATFORM)
            message(FATAL_ERROR "Static R5 provider builds require EN_V80_R5_PLATFORM=1")
        endif()
        if(NOT N_REGIONS EQUAL 1 OR NOT N_COPROCESSOR_PORTS EQUAL 1)
            message(FATAL_ERROR "The initial R5 provider requires one region and one logical co-processor port")
        endif()
        if(EN_UCLK)
            message(FATAL_ERROR "The initial R5 provider requires EN_UCLK=0 so its logical interfaces share the shell clock")
        endif()
        if(NOT COPROCESSOR_PROVIDER_COUNT EQUAL 1)
            message(FATAL_ERROR "The initial R5 provider requires exactly one registered endpoint descriptor")
        endif()
    endif()

    if(NOT EN_RPU_DIRECT_CTRL MATCHES "^[01]$")
        message(FATAL_ERROR "EN_RPU_DIRECT_CTRL must be 0 or 1")
    endif()
    if(EN_RPU_DIRECT_CTRL)
        if(NOT EN_V80_R5_PROVIDER OR NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_RPU_DIRECT_CTRL requires FDEV_NAME=v80 and EN_V80_R5_PROVIDER=1")
        endif()
        if(BUILD_STATIC AND NOT EN_V80_R5_PLATFORM)
            message(FATAL_ERROR "The static build of EN_RPU_DIRECT_CTRL requires EN_V80_R5_PLATFORM=1")
        endif()
        if(BUILD_APP)
            message(FATAL_ERROR "EN_RPU_DIRECT_CTRL belongs to static/shell builds")
        endif()
    endif()

    if(NOT EN_V80_R5_PROVIDER_MOVER MATCHES "^[01]$")
        message(FATAL_ERROR "EN_V80_R5_PROVIDER_MOVER must be 0 or 1")
    endif()
    if(EN_V80_R5_PROVIDER_MOVER)
        if(NOT EN_V80_R5_PROVIDER OR NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_V80_R5_PROVIDER_MOVER requires FDEV_NAME=v80 and EN_V80_R5_PROVIDER=1")
        endif()
        if(BUILD_STATIC AND NOT EN_V80_R5_PLATFORM)
            message(FATAL_ERROR "The static build of EN_V80_R5_PROVIDER_MOVER requires EN_V80_R5_PLATFORM=1")
        endif()
        if(EN_AMC)
            message(FATAL_ERROR "EN_V80_R5_PROVIDER_MOVER and EN_AMC both use S_AXI_LPD")
        endif()
        if(BUILD_APP)
            message(FATAL_ERROR "EN_V80_R5_PROVIDER_MOVER belongs to static/shell builds")
        endif()
    endif()

    if(BUILD_SHELL OR BUILD_STATIC)
        if(NOT PMTU_BYTES EQUAL -1)
            message(WARNING "PMTU_BYTES is deprecated; setting PMTU_HOST, PMTU_CARD and PMTU_RDMA to ${PMTU_BYTES}")
            set(PMTU_HOST ${PMTU_BYTES})
            set(PMTU_CARD ${PMTU_BYTES})
            set(PMTU_RDMA ${PMTU_BYTES})
        endif()
        _validate_packetization_sizes()

        if((SHELL_PROBE EQUAL STATIC_PROBE) AND BUILD_SHELL)
            message("** Maybe not a bad choice to set a unique probe ID for the shell.")
        endif()

        ##
        ## Set device details (part number, memory size etc.)                                                     
        ## Memory size is obtained by calculating 1 << HBM_SIZE or 1 << DDR_SIZE e.g., on the u55c,
        ## HBM_SIZE = 34, so 1 << 34 ~ 16 GB of HBM. On Versal devices, which access memory through the NoC,
        ## the addresses start from 0x4000000000, so keep track of the variable using MEM_OFFSET
        ## When using Coyote's stripe module (axi_stripe), it's necessary to know the memory size
        ## per channel (memory controller), stored in the variable MC_SIZE
        ##
        
        # u55c
        if(FDEV_NAME STREQUAL "u55c") 
            # Platform details
            set(FPGA_ARCH "ultrascale_plus")
            set(FPGA_PART xcu55c-fsvh2892-2L-e CACHE STRING "FPGA Part" FORCE)
            
            # No DDR on the u55c
            set(DDR_SIZE 0)
            set(N_DDR_CHAN 0)

            # HBM configuration
            set(HCLK_F 450)
            set(HBM_SIZE 34)

            # Striping --- effectively unused, since the RAMA IP handles striping
            set(MC_SIZE 29)
            set(N_STRIPE_CHAN 32)
            set(MEM_OFFSET 0)
        
        # u200
        elseif(FDEV_NAME STREQUAL "u200")
            # Platform details
            set(FPGA_ARCH "ultrascale_plus")
	    set(FPGA_PART xcu200-fsgd2104-2-e CACHE STRING "FPGA Part" FORCE)

            # DDR configuration
            set(DDR_SIZE 34)
            set(N_DDR_CHAN 1)

            # No HBM on the u200
            set(HCLK_F 1)
            set(HBM_SIZE 0)

            # Striping
            set(MC_SIZE ${DDR_SIZE})
            set(N_STRIPE_CHAN ${N_DDR_CHAN})
            set(MEM_OFFSET 0)

        # u250
        elseif(FDEV_NAME STREQUAL "u250")
            # Platform details
            set(FPGA_ARCH "ultrascale_plus")
            set(FPGA_PART xcu250-figd2104-2L-e CACHE STRING "FPGA Part" FORCE)

            # DDR configuration
            set(DDR_SIZE 34)
            set(N_DDR_CHAN 1)
            
            # No HBM on the u250
            set(HCLK_F 1)
            set(HBM_SIZE 0)
            
            # Striping
            set(MC_SIZE ${DDR_SIZE}) 
            set(N_STRIPE_CHAN ${N_DDR_CHAN})
            set(MEM_OFFSET 0)
        
        # u280
        elseif(FDEV_NAME STREQUAL "u280")
            # Platform details
            set(FPGA_ARCH "ultrascale_plus")
            set(FPGA_PART xcu280-fsvh2892-2L-e CACHE STRING "FPGA Part" FORCE)

            # DDR configuration
            set(DDR_SIZE 34)
            set(N_DDR_CHAN 1)
            
            # HBM configuration
            set(HCLK_F 450)
            set(HBM_SIZE 33)

            # Striping
            set(MC_SIZE ${DDR_SIZE}) 
            set(N_STRIPE_CHAN ${N_DDR_CHAN})
            set(MEM_OFFSET 0)
        
        # v80
        elseif(FDEV_NAME STREQUAL "v80")
            # Platform details
            set(FPGA_ARCH "versal")
            set(FPGA_PART xcv80-lsva4737-2MHP-e-S CACHE STRING "FPGA Part" FORCE)

            # Onboard 4 GB DDR4 (axi_noc_mc_ddr4_0). Off by default; enabled
            # automatically when EN_AMC=1 because AMC firmware on R5 places
            # its .text/.data/.bss at 0x40000000 (inside DDR_LOW0).
            # 2^32 = 4 GB.
            if(EN_AMC)
                set(DDR_SIZE 32)
                set(N_DDR_CHAN 1)
            else()
                set(DDR_SIZE 0)
                set(N_DDR_CHAN 0)
            endif()
            
            # HBM configuration
            set(HCLK_F 400)
            set(HBM_SIZE 35)
            
            # Striping for unified HBM implementation
            set(MC_SIZE 30)
            set(N_STRIPE_CHAN 32)
            set(MEM_OFFSET 274877906944) # 0x4000000000 ~ 256 GiB

            if (BUILD_SHELL OR BUILD_APP)
                # Shell builds link against an existing static checkpoint, whose
                # SCLK_F was baked in at the time of the static build. The shell's
                # clk_wiz must be configured for that exact input frequency.
                # Upstream ships a 333 MHz checkpoint and forces SCLK_F=333 here.
                # If the user has explicitly overridden SCLK_F (e.g. because they
                # rebuilt the static at a different frequency and swapped it in),
                # honor that override.
                if (NOT DEFINED CACHE{SCLK_F} OR SCLK_F STREQUAL "250")
                    message(" ** V80 with BUILD_SHELL=1 or BUILD_APP=1 selected, defaulting SCLK_F to 333 MHz to match the shipped static checkpoint")
                    set(SCLK_F 333)
                else()
                    message(" ** V80 with BUILD_SHELL=1 or BUILD_APP=1: honoring user-provided SCLK_F=${SCLK_F} (must match the static checkpoint actually in use)")
                endif()
            endif()
        
        # Fail on unsupported device
        else()
            message(FATAL_ERROR "Target device not supported.")
        endif()
        message("** Target platform ${FDEV_NAME}")

        # Three host channels: streaming data host <-> vFPGA, migration channel (sync/offload), and, PR & WB channel
        set(N_HCHAN 3)

        ##
        ## DDR and HBM support
        ## ! u280 has both DDR and HBM, HBM enabled by default; if DDR is required add u280 in DDR_DEV and remove it from HBM_DEV
        ## ! v80 has both DDR and HBM, HBM is enabled by default and supported; DDR not supported yet
        ##
        set(DDR_DEV "u200" "u250")
        set(HBM_DEV "u55c" "u280" "v80")

        list(FIND DDR_DEV ${FDEV_NAME} TMP_DEV)
        if(NOT TMP_DEV EQUAL -1)
            set(AV_DDR 1)
        else()
            set(AV_DDR 0)
        endif()

        list(FIND HBM_DEV ${FDEV_NAME} TMP_DEV)
        if(NOT TMP_DEV EQUAL -1)
            set(AV_HBM 1)
        else()
            set(AV_HBM 0)
        endif()

        ##
        ## User logic
        ##
        # Max regions
        set(MULT_REGIONS 0)
        if(N_REGIONS GREATER 1)
            set(MULT_REGIONS 1)
        endif()
        if(NOT N_REGIONS MATCHES "^[1-9][0-9]*$")
            message(FATAL_ERROR "N_REGIONS must be a positive integer")
        endif()
        # V80's shared NoC topologies extend flat builds to 32 regions. The
        # application-reconfiguration flow retains its 15-region contract.
        if(N_REGIONS GREATER 32)
            message(FATAL_ERROR "Max 32 vFPGAs supported")
        endif()
        if(N_REGIONS GREATER 15 AND (EN_PR OR NOT FDEV_NAME STREQUAL "v80"))
            message(FATAL_ERROR "Max 15 vFPGAs supported with application reconfiguration or non-V80 targets")
        endif()

        # Number of configurations needs to be 1 without PR
        if(N_CONFIG GREATER 1 AND NOT EN_PR)
            message(FATAL_ERROR "When PR is not enabled only one configuration of the shell should exist.")
        endif()

        # Check PCIe Gen for Versal devices
        if(FPGA_ARCH STREQUAL "versal")
            if (NOT (PCIE_GEN EQUAL 4 OR PCIE_GEN EQUAL 5))
                message(FATAL_ERROR "Versal devices only support PCIe Gen4x16 or Gen5x8.")
            else()
                # PCIe transceiver signal is 16 bits for Gen4x16
                # and 8 bits for Gen5x8
                if (PCIE_GEN EQUAL 4)
                    set(PCIE_GT_BITS 16)
                else()
                    set(PCIE_GT_BITS 8)
                endif()
            endif()
        else()
            # UltraScale+ devices only support PCIe Gen3x16, therefore 16 bits
            set(PCIE_GT_BITS 16)
        endif()

        # User regs
        set(EN_USER_REG 0)

        # Static synthesis does not have PR
        if(BUILD_STATIC AND EN_PR) 
            message(FATAL_ERROR "Static builds do not support PR.")
        endif()

        # Check if the shell pblock option is valid; the shell floorplan (and shell reconfiguration) can only be disabled when:
        # 1. Running a static build, as the entire design is re-synthesized and re-implemented (with no pre-routed checkpoints with prior constraints)
        # 2. When enabling vFPGA reconfiguration on Versal devices (EN_PR=1), as nested reconfiguration is not supported on Versal devices (may become available in future Vivado releases)
        # - The shell pblock cannot be disabled during the shell design flow (BUILD_SHELL=1), as it relies on a routed and locked static checkpoint, which already contains the shell floorplan (and marks it as reconfigurable)
        # TODO: What about app flow?
        set(SHELL_PBLOCK_OPT_VALID 0)
        if(EN_PR AND FPGA_ARCH STREQUAL "versal")
            set(SHELL_PBLOCK_OPT_VALID 1)
        elseif(BUILD_STATIC)
            set(SHELL_PBLOCK_OPT_VALID 1)
        elseif(BUILD_SHELL)
            if(EN_SHELL_PBLOCK)
                set(SHELL_PBLOCK_OPT_VALID 1)
            else()
                set(SHELL_PBLOCK_OPT_VALID 0)
            endif()
        endif()

        if (NOT SHELL_PBLOCK_OPT_VALID)
            message(FATAL_ERROR "The shell pblock option (EN_SHELL_PBLOCK) can only be disabled for (1) static builds of (BUILD_STATIC=1) or (2) builds for Versal devices with application-level reconfiguration (EN_PR=1).")
        endif()

        # Check nested reconfiguration isn't enabled
        if (FPGA_ARCH STREQUAL "versal" AND EN_PR AND EN_SHELL_PBLOCK)
            message(FATAL_ERROR "Versal devices do not support nested reconfiguration yet; to enable application-level reconfiguration (EN_PR=1), disable shell reconfiguration (EN_SHELL_PBLOCK=0)")
        endif()

        # Period
        period_calc("1000.0 / ${ACLK_F}" ACLK_P)
        period_calc("1000.0 / ${NCLK_F}" NCLK_P)
        period_calc("1000.0 / ${UCLK_F}" UCLK_P)
        period_calc("1000.0 / ${HCLK_F}" HCLK_P)
        period_calc("1000.0 / ${SCLK_F}" SCLK_P)

        ##
        ## Network
        ##
        set(EN_DCARD 0)
        set(EN_HCARD 0)

        if(EN_TCP)
            set(N_TCP_CHAN 1)
            set(TCP_STACK_EN 1 CACHE BOOL "Enable TCP/IP stack")
        else()
            set(N_TCP_CHAN 0)
            set(TCP_STACK_EN 0 CACHE BOOL "Enable TCP/IP stack")
        endif()
        if(EN_RDMA)
            set(N_RDMA_CHAN 1)
            set(ROCE_STACK_EN 1 CACHE BOOL "RDMA stack disabled.")
        else()
            set(N_RDMA_CHAN 0)
            set(ROCE_STACK_EN 0 CACHE BOOL "RDMA stack disabled.")
        endif() 

        if(EN_TCP OR EN_RDMA)
            if(AV_DDR)  
                set(EN_DCARD 1)
                set(EN_HCARD 0)
                if(N_DDR_CHAN EQUAL 0)
                    set(N_DDR_CHAN 1)
                endif()
            elseif(AV_HBM)
                set(EN_DCARD 0)
                set(EN_HCARD 1)
            endif()
        else()
            if(EN_MEM)
                if(AV_DDR)
                    set(EN_DCARD 1)
                    set(EN_HCARD 0)
                elseif(AV_HBM)
                    set(EN_DCARD 0)
                    set(EN_HCARD 1)
                endif()
            endif()
        endif()

        # Top net enabled
        if(EN_RDMA OR EN_TCP OR EN_SNIFFER OR EN_NET_RAW)
            set(EN_NET 1)
        else()
            set(EN_NET 0)
        endif()

        # Raw Ethernet removes network_stack, so anything that consumes or
        # produces through the stack is incompatible with it.
        if(EN_NET_RAW AND (EN_RDMA OR EN_TCP OR EN_SNIFFER))
            message(FATAL_ERROR "EN_NET_RAW bypasses the network stack, so it cannot be combined with "
                                "EN_RDMA, EN_TCP or EN_SNIFFER; those all sit on top of the stack.")
        endif()
        if(EN_NET_RAW AND EN_STATS)
            message(FATAL_ERROR "EN_NET_RAW bypasses the network stack, which is what produces net_stats; "
                                "set EN_STATS=0. MAC bring-up status is exposed to the vFPGA instead.")
        endif()
        if(EN_NET_RAW AND NOT NET_RAW_VFPGA_ID MATCHES "^[0-9]+$")
            message(FATAL_ERROR "NET_RAW_VFPGA_ID must be a nonnegative integer")
        endif()
        if(EN_NET_RAW AND NET_RAW_VFPGA_ID GREATER_EQUAL N_REGIONS)
            message(FATAL_ERROR "NET_RAW_VFPGA_ID (${NET_RAW_VFPGA_ID}) must be a valid vFPGA index, i.e. < N_REGIONS (${N_REGIONS}).")
        endif()

        # Versal networking uses DCMAC (200 Gb/s) — ported from
        # fpgasystems/Versal-DCMAC into hw/hdl/network/dcmac/ and
        # hw/bd/versal/cr_dcmac.tcl. Only V80 has a board_config.tcl entry
        # so far; other Versal boards (VHK158, VPK120) need an entry added
        # before EN_NET works on them.
        if (EN_NET AND FPGA_ARCH STREQUAL "versal" AND NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_NET on Versal currently requires FDEV_NAME=v80 "
                                "(no DCMAC site mapping for ${FDEV_NAME} in board_config.tcl).")
        endif()

        # The network stack's HLS cores have not been built for a Versal part,
        # so Versal networking is raw-Ethernet only for now.
        if (EN_NET AND FPGA_ARCH STREQUAL "versal" AND NOT EN_NET_RAW)
            message(FATAL_ERROR "Networking on Versal currently requires EN_NET_RAW=1: the network stack's "
                                "HLS cores (ip_handler, icmp_server, mac_ip_encode, arp_server_subnet) come "
                                "from the fpga-network-stack submodule and are not built for Versal parts.")
        endif()

        # The DCMAC and its GT quad cannot live inside a reconfigurable
        # partition. Both configurations that Coyote allows on Versal keep
        # inst_shell static (a flat BUILD_STATIC link, or EN_PR=1 with the
        # vFPGA as the only RP), so the requirement is just EN_SHELL_PBLOCK=0.
        if (EN_NET AND FPGA_ARCH STREQUAL "versal" AND EN_SHELL_PBLOCK)
            message(FATAL_ERROR "EN_NET on Versal requires EN_SHELL_PBLOCK=0. With the shell floorplanned "
                                "as a reconfigurable partition, the DCMAC hard block and its GT quad would "
                                "land inside an RP. Use BUILD_STATIC=1 (flat link) or EN_PR=1.")
        endif()

        # On Versal, EN_NET_0/EN_NET_1 select the DCMAC site rather than a CMAC
        # instance, and with it the reachable QSFP cage:
        #   EN_NET_0 -> DCMAC_X1Y1 -> GTM_QUAD_X1Y7, bank 209 -> qsfp0
        #   EN_NET_1 -> DCMAC_X0Y2 -> GTM_QUAD_X0Y9, bank 111 -> qsfp3
        # The pair is already mutually exclusive (checked further down), which
        # is what dcmac_axis_wrapper.sv's `ifdef EN_NET_1 relies on to pick the
        # block design module name.
        if (EN_NET AND FPGA_ARCH STREQUAL "versal")
            if (EN_NET_1)
                message(STATUS "Versal networking: DCMAC index 1 (DCMAC_X0Y2), bank 111 -> QSFP cage 3.")
            else()
                message(STATUS "Versal networking: DCMAC index 0 (DCMAC_X1Y1), bank 209 -> QSFP cage 0.")
            endif()
        endif()

        # nclk carries the raw Ethernet stream at 512 bits, so sustaining the
        # DCMAC's 200 Gb/s needs at least 390.625 MHz. Below that, a full-rate
        # RX burst overruns the block design's RX CDC FIFO and frames are lost;
        # there is no drop logic on this path. Coyote's 250 MHz default is
        # therefore raised to 400 MHz (204.8 Gb/s, matching the ACLK_F already
        # recommended for V80 Gen5) unless the user asked for something else.
        if(EN_NET AND FPGA_ARCH STREQUAL "versal")
            if(ACLK_F LESS 391)
                message(WARNING "ACLK_F=${ACLK_F} MHz limits the 512-bit raw Ethernet application path below 200 Gb/s; use ACLK_F>=391 for line rate.")
            endif()
            if(NCLK_F EQUAL 250)
                set(NCLK_F 400)
                # NCLK_P was derived from the old value further up, so redo it.
                period_calc("1000.0 / ${NCLK_F}" NCLK_P)
                message(STATUS "Versal networking: raising NCLK_F from the 250 MHz default to 400 MHz "
                               "so the user side can absorb the DCMAC's 200 Gb/s line rate.")
            elseif(NCLK_F LESS 391)
                message(WARNING "NCLK_F=${NCLK_F} MHz gives ${NCLK_F}*512 b/s < 200 Gb/s on the raw Ethernet "
                                "path. Sustained full-rate receive will overrun the DCMAC RX FIFO and drop "
                                "frames. Use NCLK_F>=391 for line rate.")
            endif()
        endif()


        # Mult user channels
        set(MULT_RDMA_AXI 0)
        if(N_RDMA_AXI GREATER 1)
            set(MULT_RDMA_AXI 1)
        endif()

        set(MULT_TCP_AXI 0)
        if(N_TCP_AXI GREATER 1)
            set(MULT_TCP_AXI 1)
        endif()

        # WBs
        set(N_WBS 2)
        if(EN_RDMA)
            set(N_WBS 4)
        endif()

        # Ports: CMAC can be on at most one QSFP. With EN_AURORA_1=1, Aurora
        # occupies QSFP1 in parallel to CMAC on QSFP0 (the typical setup).
        if(EN_NET_0 AND EN_NET_1)
            message(FATAL_ERROR "Both CMAC ports (EN_NET_0 and EN_NET_1) enabled; CMAC supports only one QSFP at a time.")
        endif()
        if(EN_AURORA_1 AND EN_NET_1)
            message(FATAL_ERROR "EN_AURORA_1 and EN_NET_1 both enabled; both want the QSFP1 cage.")
        endif()
        if(EN_AURORA_1 AND NOT FDEV_NAME STREQUAL "u280")
            message(FATAL_ERROR "Aurora QSFP1 pin mappings currently require FDEV_NAME=u280")
        endif()
        if(EN_AURORA_1 AND NOT N_AURORA_AXI EQUAL 1)
            message(FATAL_ERROR "Aurora currently exposes exactly one stream per vFPGA")
        endif()

        ##
        ## Peer link
        ##
        if(NOT EN_PEER)
            set(PEER_BACKEND "none")
            set(PEER_CONNECTOR "none")
            set(PEER_FLOW_CONTROL_MODE "none")
            set(PEER_WIRE_CONTRACT "none")
            if(EN_EXTERNAL_DYNAMIC_SERVICE_PEER_ENDPOINTS)
                message(FATAL_ERROR "The external dynamic service declares PEER_ENDPOINTS but EN_PEER=0")
            endif()
        else()
            if(NOT EN_EXTERNAL_DYNAMIC_SERVICE_PEER_ENDPOINTS)
                message(FATAL_ERROR "EN_PEER=1 requires an external dynamic service registered with PEER_ENDPOINTS; "
                                    "peer links terminate at the resident service")
            endif()
            if(NOT PEER_BACKEND STREQUAL "aurora_gtm")
                message(FATAL_ERROR "Unsupported PEER_BACKEND '${PEER_BACKEND}'. Supported: aurora_gtm.")
            endif()
            if(NOT FDEV_NAME STREQUAL "v80" OR NOT FPGA_ARCH STREQUAL "versal")
                message(FATAL_ERROR "PEER_BACKEND=aurora_gtm requires FDEV_NAME=v80")
            endif()
            if(NOT (PEER_QSFP EQUAL 0 OR PEER_QSFP EQUAL 3))
                message(FATAL_ERROR "PEER_QSFP must be 0 or 3 (the V80 cages with a dedicated reference clock)")
            endif()
            if(PEER_QSFP EQUAL 0 AND EN_NET_0 AND EN_NET)
                message(FATAL_ERROR "The QSFP0 peer link and DCMAC index 0 (EN_NET_0) both use QSFP cage 0")
            endif()
            if(PEER_QSFP EQUAL 3 AND EN_NET_1 AND EN_NET)
                message(FATAL_ERROR "The QSFP3 peer link and DCMAC index 1 (EN_NET_1) both use QSFP cage 3")
            endif()
            if(EN_SHELL_PBLOCK)
                message(FATAL_ERROR "PEER_BACKEND=aurora_gtm requires EN_SHELL_PBLOCK=0: the GTM quad and "
                                    "the transport stay resident in the shell, outside any reconfigurable partition")
            endif()
            if(NOT BUILD_STATIC)
                message(FATAL_ERROR "PEER_BACKEND=aurora_gtm requires BUILD_STATIC=1: the cage's transceiver "
                                    "and reference-clock pins are top-level ports, which the shipped static "
                                    "checkpoints do not have")
            endif()
            if(EN_UCLK)
                message(FATAL_ERROR "Peer links require EN_UCLK=0; the service and the transport share aclk")
            endif()
            set(PEER_CONNECTOR "QSFP${PEER_QSFP}")
            set(PEER_FLOW_CONTROL_MODE "aurora-immediate-nfc")
            set(PEER_WIRE_CONTRACT "aurora64b66b-4x25g78-nfc-crc-bytelane-1")
            message(STATUS "Peer link: Aurora 64B/66B on V80 ${PEER_CONNECTOR}, wire contract ${PEER_WIRE_CONTRACT}")
        endif()
        # The shipped static checkpoints take 15 vFPGA interrupts (N_USR_IRQ),
        # so a shell with more vFPGAs only links against a rebuilt static.
        if(N_REGIONS GREATER 15 AND BUILD_SHELL AND NOT BUILD_STATIC)
            message(FATAL_ERROR "N_REGIONS=${N_REGIONS} exceeds the 15 vFPGA interrupts of the "
                                "shipped static checkpoint; rebuild the static layer with "
                                "BUILD_STATIC=1 and BUILD_SHELL=0.")
        endif()
        if(EN_HOST_NOC AND (NOT FDEV_NAME STREQUAL "v80" OR NOT EN_STRM))
            message(FATAL_ERROR "EN_HOST_NOC requires V80 host streaming (FDEV_NAME=v80, EN_STRM=1)")
        endif()
        if(EN_AMC AND NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_AMC=1 is only supported on V80 (FDEV_NAME=v80).")
        endif()
        if(EN_APU AND NOT FDEV_NAME STREQUAL "v80")
            message(FATAL_ERROR "EN_APU=1 is only supported on V80 (FDEV_NAME=v80).")
        endif()
        if(NOT EN_APU_DIRECT_CTRL MATCHES "^[01]$" OR NOT APU_DIRECT_CTRL_STAGES MATCHES "^[0-4]$")
            message(FATAL_ERROR "EN_APU_DIRECT_CTRL must be 0 or 1 and APU_DIRECT_CTRL_STAGES 0..4")
        endif()
        if(EN_APU_DIRECT_CTRL AND NOT EN_APU)
            message(FATAL_ERROR "EN_APU_DIRECT_CTRL=1 requires EN_APU=1")
        endif()
        # EN_APU no longer requires EN_AMC: cr_pci.tcl brings the DDR4 controller,
        # the M00_INI NoC route, the PMC->DDR load path and the host PCIe window
        # up for EITHER consumer, so the APU can ride alongside the R5
        # coprocessor provider (FPD_CCI_NOC vs M_AXI_LPD -- no collision).
        if(EN_AMC AND NOT IS_DIRECTORY "${AVED_IPREPO_PATH}")
            message(FATAL_ERROR "EN_AMC=1 but AVED_IPREPO_PATH does not exist: ${AVED_IPREPO_PATH}")
        endif()
        if(EN_AMC AND NOT BUILD_STATIC)
            message(WARNING "EN_AMC=1 modifies the static layer (adds GCQ + axi_noc_mc_ddr4_0). "
                            "The shipped V80 static checkpoint does not include these. "
                            "You probably want -DBUILD_STATIC=1 for the first build.")
        endif()
        set(QSFP 0)
        if(EN_NET_1)
            set(QSFP 1)
        endif()

        ##
        ## Memory
        ##

        # Total AXI memory channels
        if(EN_HCARD OR EN_DCARD)
            set(EN_CARD 1)
        else()
            set(EN_CARD 0)
        endif()

        if(FPGA_ARCH STREQUAL "versal" AND HBM_SPLIT EQUAL 1)
            message(WARNING "Versal device selected, HBM splitting not supported yet; building with default HBM interface")
            set(HBM_SPLIT 0)
        endif()

        # Total memory AXI channels
        set(N_MEM_CHAN 0)
        set(N_NET_CHAN 0)
        MATH(EXPR N_NET_CHAN "${N_TCP_CHAN} + ${N_RDMA_CHAN}")
        if(EN_MEM)
            MATH(EXPR N_MEM_CHAN "${N_REGIONS} * ${N_CARD_AXI} + 1 + ${N_MEM_CHAN}")
        endif()
        if(EN_TCP OR EN_RDMA)
            MATH(EXPR N_MEM_CHAN "${N_NET_CHAN} + ${N_MEM_CHAN}")
        endif()

        # Most boards only up to 4
        if(EN_DCARD)
            if((N_DDR_CHAN GREATER 4) OR (N_DDR_CHAN LESS 1))
                message(FATAL_ERROR "Number of DDR channels misconfigured.")
            endif()
        endif()

        set(DDR_0 0) # Bottom SLR (TODO: Check this stuff, might be completely different)
        set(DDR_1 0) # Mid SLRs
        set(DDR_2 0) # Mid SLRs
        set(DDR_3 0) # Top SLR

        if(DDR_AUTO)
            if(EN_DCARD)
                if(N_DDR_CHAN GREATER 0)
                    set(DDR_0 1)
                endif()
                if(N_DDR_CHAN GREATER 1)
                    set(DDR_1 1)
                endif()
                if(N_DDR_CHAN GREATER 2)
                    set(DDR_2 1)
                    set(DDR_3 1)
                endif()
            endif()
        endif()

        # On UltraScale+ HBM devices, striping is done through the RAMA IP in the design_hbm BD, so bypass Coyote's striping module
        # On UltraScale+ DDR devices, striping is enabled when more than one DDR channel is enabled
        set(EN_MEM_STRIPE 0)
        if((N_DDR_CHAN GREATER 1) AND EN_DCARD AND (FPGA_ARCH STREQUAL "ultrascale_plus"))
            set(EN_MEM_STRIPE 1)
        endif()

        # To reduce PC collisions, striping is enabled on Versal devices with 'unified' HBM implementation
        if(FPGA_ARCH STREQUAL "versal" AND HBM_IMPL STREQUAL "unified")
            set(EN_MEM_STRIPE 1)
        endif()

        # Compare for mismatch
        if(EN_DCARD)
            MATH(EXPR N_DDRS "${DDR_0}+${DDR_1}+${DDR_2}+${DDR_3}")
            if(NOT N_DDRS EQUAL ${N_DDR_CHAN})
                message(FATAL_ERROR "DDRs have not been configured properly.")
            endif()
        endif()

        ##
        ## Enzian --- DEPRECATED
        ##

        # Enzian currently doesn't support any form of AVX
        set(POL_INV 0)
        if(FDEV_NAME STREQUAL "enzian")
        if(EN_AVX)
            message("AVX instructions not supported on the Enzian platform currently. Force disable.")
            set(EN_AVX 0)
        endif()
        if(EN_NET)
            set(POL_INV 1)
        endif()
        endif()

        ##
        ## Control regs
        ##

        set(EN_GP_CTRL 0)
        if(N_GP_CTRL GREATER 0)
            set(EN_GP_CTRL 1)
        endif()
        set(EN_GP_STAT 0)
        if(N_GP_STAT GREATER 0)
            set(EN_GP_STAT 1)
        endif()
        set(EN_GP_RW 0)
        if(N_GP_RW GREATER 0)
            set(EN_GP_RW 1)
        endif()


        ##
        ## Rest of parameters
        ##

        set(N_SCHAN 0 CACHE STRING "Total number of shell crossing channels.")
        MATH(EXPR N_SCHAN "${N_HCHAN}-1")

        set(N_CHAN 0)
        if(EN_STRM)
            MATH(EXPR N_CHAN "${N_CHAN}+1")
        endif()
        if(EN_MEM)
            MATH(EXPR N_CHAN "${N_CHAN}+1")
        endif()

        set(NN 0)
        set(STRM_CHAN -1 CACHE STRING "Stream channel.")
        set(CARD_CHAN -1 CACHE STRING "Memory channel.")
        set(MULT_STRM_AXI 0)
        set(MULT_CARD_AXI 0)
        if(EN_STRM)
            set(STRM_CHAN ${NN})
            MATH(EXPR NN "${NN}+1")
            if(N_STRM_AXI GREATER 1)
                set(MULT_STRM_AXI 1)
            endif()
        endif()
        if(EN_MEM)
            set(CARD_CHAN ${NN})
            MATH(EXPR NN "${NN}+1")
            if(N_CARD_AXI GREATER 1)
                set(MULT_CARD_AXI 1)
            endif()
        endif()

        set(EN_XCH_0 0 CACHE STRING "Status counter channel 0.")
        set(EN_XCH_1 0 CACHE STRING "Status counter channel 1.")
        if(N_CHAN GREATER 0)
            set(EN_XCH_0 1)
        endif()
        if(N_CHAN GREATER 1)
            set(EN_XCH_1 1)
        endif()

    else()
        if(SHELL_PATH EQUAL "0")
            message(FATAL_ERROR "External shell path not provided.")
        endif()

        # Application implementation resources belong to the current build,
        # not to the historical shell-export recipe.
        set(_application_comp_cores "${COMP_CORES}")
        # The application wrapper is part of the application partition, so an
        # application may forward host streams even if its shell export
        # predates the option; an export that forwards cannot be overridden.
        set(_application_user_host_forward "${EN_USER_HOST_FORWARD}")

        set(COPROCESSOR_REQUESTED_PORTS ${N_COPROCESSOR_PORTS})
        set(COPROCESSOR_REQUESTED_INTERFACE_VERSION ${COPROCESSOR_INTERFACE_VERSION})
        set(COPROCESSOR_REQUESTED_STREAM_ABI ${COPROCESSOR_STREAM_ABI})
        set(COPROCESSOR_REQUESTED_STREAM_DATA_BITS ${COPROCESSOR_STREAM_DATA_BITS})
        set(COPROCESSOR_REQUESTED_STREAM_ID_BITS ${COPROCESSOR_STREAM_ID_BITS})
        set(COPROCESSOR_REQUESTED_MAX_PACKET_BYTES ${COPROCESSOR_MAX_PACKET_BYTES})
        set(COPROCESSOR_REQUESTED_MMIO_ABI ${COPROCESSOR_MMIO_ABI})
        set(COPROCESSOR_REQUESTED_MMIO_ADDR_BITS ${COPROCESSOR_MMIO_ADDR_BITS})
        set(COPROCESSOR_REQUESTED_MMIO_DATA_BITS ${COPROCESSOR_MMIO_DATA_BITS})
        set(COPROCESSOR_REQUESTED_GENERATION_BITS ${COPROCESSOR_BINDING_GENERATION_BITS})

        # Clear local defaults so an old or incomplete shell export cannot be
        # mistaken for a compatible co-processor contract.
        set(COPROCESSOR_INTERFACE_PRESENT 0)
        set(N_COPROCESSOR_PORTS 0)
        set(COPROCESSOR_INTERFACE_VERSION 0)
        set(COPROCESSOR_STREAM_ABI 0)
        set(COPROCESSOR_STREAM_DATA_BITS 0)
        set(COPROCESSOR_STREAM_ID_BITS 0)
        set(COPROCESSOR_MAX_PACKET_BYTES 0)
        set(COPROCESSOR_MMIO_ABI 0)
        set(COPROCESSOR_MMIO_ADDR_BITS 0)
        set(COPROCESSOR_MMIO_DATA_BITS 0)
        set(COPROCESSOR_BINDING_GENERATION_BITS 0)
        set(COPROCESSOR_PROVIDER_COUNT 0)
        set(COPROCESSOR_PROVIDER_DESCRIPTORS "")
        # Missing flags in older exports describe the default application interface.
        # A peer link is owned by the resident service, so it does not change
        # the application interface; an older export simply has none.
        set(EN_PEER 0)
        set(PEER_BACKEND "none")
        set(PEER_CONNECTOR "none")
        set(PEER_FLOW_CONTROL_MODE "none")
        set(PEER_WIRE_CONTRACT "none")
        set(EN_EXTERNAL_DYNAMIC_SERVICE_PEER_ENDPOINTS 0)
        set(EN_USER_HOST_OUTPUT_REG 0)
        set(EN_USER_HOST_FORWARD 0)
        set(EN_DEBUG_RESET_COPIES 0)
        set(EN_APP_RESET_COPIES 0)
        set(EN_P2P 0)
        set(EN_HOST_NOC 0)
        set(N_AURORA_AXI 1)
        set(NET_RAW_VFPGA_ID 0)
        set(EN_NET_RAW 0)
        set(EN_AURORA_1 0)
        set(EN_AMC 0)
        set(EN_APU 0)
        set(EN_APU_DIRECT_CTRL 0)
        set(APU_DIRECT_CTRL_STAGES 1)
        set(EN_CPM_SHIM_PBLOCK 0)
        set(V80_R5_PROVIDER_MAX_PACKET_BEATS 64)
        if(NOT PMTU_BYTES EQUAL -1)
            message(WARNING "PMTU_BYTES is ignored in the app flow; the shell's values are used")
        endif()
        # A shell owns packetization; app-local cache values cannot fill gaps.
        foreach(P PMTU_HOST PMTU_CARD PMTU_RDMA PMTU_TCP PMTU_BYTES)
            set(${P} "")
        endforeach()
        include("${SHELL_PATH}/export.cmake")
        set(_pmtu_export_fields 0)
        foreach(P PMTU_HOST PMTU_CARD PMTU_RDMA PMTU_TCP)
            if(NOT "${${P}}" STREQUAL "")
                math(EXPR _pmtu_export_fields "${_pmtu_export_fields} + 1")
            endif()
        endforeach()
        if(_pmtu_export_fields EQUAL 0 AND NOT "${PMTU_BYTES}" STREQUAL "")
            foreach(P PMTU_HOST PMTU_CARD PMTU_RDMA PMTU_TCP)
                set(${P} "${PMTU_BYTES}")
            endforeach()
        elseif(NOT _pmtu_export_fields EQUAL 4 OR NOT "${PMTU_BYTES}" STREQUAL "")
            message(FATAL_ERROR "Shell export must provide all four PMTU fields or legacy PMTU_BYTES, not both")
        endif()
        _validate_packetization_sizes()
        set(COMP_CORES "${_application_comp_cores}")
        if(_application_user_host_forward)
            set(EN_USER_HOST_FORWARD 1)
        endif()

        if(COPROCESSOR_REQUESTED_PORTS GREATER 0 AND NOT COPROCESSOR_INTERFACE_PRESENT EQUAL 1)
            message(FATAL_ERROR "Application requires logical co-processor ports, but the shell exports no complete co-processor contract")
        endif()
        if(COPROCESSOR_REQUESTED_PORTS GREATER N_COPROCESSOR_PORTS)
            message(FATAL_ERROR "Application requires ${COPROCESSOR_REQUESTED_PORTS} logical co-processor ports, but the shell exports ${N_COPROCESSOR_PORTS}")
        endif()
        if(COPROCESSOR_REQUESTED_PORTS GREATER 0 AND
           (NOT COPROCESSOR_REQUESTED_INTERFACE_VERSION EQUAL COPROCESSOR_INTERFACE_VERSION OR
            NOT COPROCESSOR_REQUESTED_STREAM_ABI EQUAL COPROCESSOR_STREAM_ABI OR
            NOT COPROCESSOR_REQUESTED_STREAM_DATA_BITS EQUAL COPROCESSOR_STREAM_DATA_BITS OR
            NOT COPROCESSOR_REQUESTED_STREAM_ID_BITS EQUAL COPROCESSOR_STREAM_ID_BITS OR
            NOT COPROCESSOR_REQUESTED_MAX_PACKET_BYTES EQUAL COPROCESSOR_MAX_PACKET_BYTES OR
            NOT COPROCESSOR_REQUESTED_MMIO_ABI EQUAL COPROCESSOR_MMIO_ABI OR
            NOT COPROCESSOR_REQUESTED_MMIO_ADDR_BITS EQUAL COPROCESSOR_MMIO_ADDR_BITS OR
            NOT COPROCESSOR_REQUESTED_MMIO_DATA_BITS EQUAL COPROCESSOR_MMIO_DATA_BITS OR
            NOT COPROCESSOR_REQUESTED_GENERATION_BITS EQUAL COPROCESSOR_BINDING_GENERATION_BITS))
            message(FATAL_ERROR "Application co-processor interface is incompatible with the exported shell")
        endif()

        if(EN_PR EQUAL 0)
            message(FATAL_ERROR "PR not enabled in the shell.")
        endif()

    endif()

    # Optional registered host egress inside each application partition.
    # Application builds inherit this setting from their exact parent export.
    if(NOT DEFINED EN_USER_HOST_OUTPUT_REG)
        set(EN_USER_HOST_OUTPUT_REG 0)
    endif()
    if(EN_USER_HOST_OUTPUT_REG)
        set(EN_USER_HOST_OUTPUT_REG 1)
    else()
        set(EN_USER_HOST_OUTPUT_REG 0)
    endif()
    if(EN_USER_HOST_FORWARD)
        set(EN_USER_HOST_FORWARD 1)
    else()
        set(EN_USER_HOST_FORWARD 0)
    endif()

    if(EN_DEBUG_RESET_COPIES)
        if(NOT FPGA_ARCH STREQUAL "versal" OR N_REGIONS LESS 2 OR N_REGIONS GREATER 14)
            message(FATAL_ERROR "Independent debug resets require Versal with 2..14 regions")
        endif()
        set(EN_DEBUG_RESET_COPIES 1)
    else()
        set(EN_DEBUG_RESET_COPIES 0)
    endif()
    if(NOT DEFINED EN_APP_RESET_COPIES)
        set(EN_APP_RESET_COPIES 0)
    endif()
    if(EN_APP_RESET_COPIES)
        if(NOT FPGA_ARCH STREQUAL "versal" OR N_REGIONS LESS 1 OR N_REGIONS GREATER 15)
            message(FATAL_ERROR "Independent application resets require Versal with 1..15 regions")
        endif()
        set(EN_APP_RESET_COPIES 1)
    else()
        set(EN_APP_RESET_COPIES 0)
    endif()
    _validate_external_dynamic_service()
    _validate_coprocessor_interface()
    _validate_application_rebuild_regions()
endmacro()

# Load applications
macro(load_apps)

    if(N_REGIONS EQUAL 0)
        message(FATAL_ERROR "N_REGIONS not set.")
    endif()

    # Load shell
    MATH(EXPR NN "2 * ${N_REGIONS} * ${N_CONFIG}")
    if(NOT ${ARGC} EQUAL ${NN}) 
        message(FATAL_ERROR "Provide N_REGIONS * N_CONFIG apps.")
    endif()

    set(APP_VARS "")
    set(c_idx 0)
    set(v_idx 0)
    while(c_idx LESS N_CONFIG)
        while(v_idx LESS N_REGIONS)
            set(APP_VARS "${APP_VARS}VFPGA_C${c_idx}_${v_idx};")
            MATH(EXPR v_idx "${v_idx}+1")    
        endwhile()
        MATH(EXPR c_idx "${c_idx}+1")
        set(v_idx 0)
    endwhile()

    cmake_parse_arguments(
        "APPS" # prefix of output variables
        ""
        ""
        "${APP_VARS}"
        ${ARGN}
    )

    set(c_idx 0)
    set(v_idx 0)
    MATH(EXPR NN "${N_REGIONS}-1")
    set(APPS_ALL "")
    message("**")
    message("** ─── Applications")
    
    while(c_idx LESS N_CONFIG)
        message("**   └── Config ${c_idx}")

        while(v_idx LESS N_REGIONS)
            if(NOT DEFINED "APPS_VFPGA_C${c_idx}_${v_idx}")
                message(FATAL_ERROR "Missing arguments.")
            endif()

            list(LENGTH "APPS_VFPGA_C${c_idx}_${v_idx}" l_tmp)
            if(NOT l_tmp EQUAL 1)
                message(FATAL_ERROR "Wrong number of arguments provided, ${l_tmp}.")
            endif()

            if(v_idx LESS NN)            
                set(TMP_P "**     ├── vFPGA ${v_idx}:")
            else()
                set(TMP_P "**     └── vFPGA ${v_idx}:")  
            endif()
            set(TMP_P "${TMP_P} path:")
            set(t_idx 0)
            foreach(vf_app IN LISTS "APPS_VFPGA_C${c_idx}_${v_idx}")
                set(TMP_P "${TMP_P} ${vf_app}")
                set(APPS_ALL "${APPS_ALL}set vfpga_c${c_idx}_${v_idx} \"${vf_app}\"\n")
                separate_arguments(vf_app_source_dirs UNIX_COMMAND "${vf_app}")
                foreach(vf_app_source_dir IN LISTS vf_app_source_dirs)
                    get_filename_component(vf_app_source_abs "${vf_app_source_dir}"
                        ABSOLUTE BASE_DIR "${CMAKE_SOURCE_DIR}")
                    list(APPEND APPLICATION_SOURCE_DIRS "${vf_app_source_abs}")
                    _coyote_source_requires_hls(source_requires_hls "${vf_app_source_abs}")
                    if(source_requires_hls)
                        set(COYOTE_HLS_REQUIRED 1)
                    endif()
                endforeach()
                MATH(EXPR t_idx "${t_idx}+1")
            endforeach()
            message("${TMP_P}")

            MATH(EXPR v_idx "${v_idx}+1")
        endwhile()
        MATH(EXPR c_idx "${c_idx}+1")
        set(v_idx 0)
    endwhile()
    message("**")

    set(LOAD_APPS 1)

endmacro()

# Generate templated scripts, from the parameters configured here
macro(gen_scripts)
    _coyote_paths_to_tcl(EXTERNAL_DYNAMIC_SERVICE_SOURCES_TCL ${EXTERNAL_DYNAMIC_SERVICE_SOURCES})
    _coyote_paths_to_tcl(EXTERNAL_DYNAMIC_SERVICE_INCLUDE_DIRS_TCL ${EXTERNAL_DYNAMIC_SERVICE_INCLUDE_DIRS})
    _coyote_paths_to_tcl(EXTERNAL_DYNAMIC_SERVICE_INIT_TCL_TCL ${EXTERNAL_DYNAMIC_SERVICE_INIT_TCL})
    _coyote_paths_to_tcl(COPROCESSOR_PROVIDER_SOURCES_TCL ${COPROCESSOR_PROVIDER_SOURCES})
    _coyote_paths_to_tcl(COPROCESSOR_PROVIDER_INCLUDE_DIRS_TCL ${COPROCESSOR_PROVIDER_INCLUDE_DIRS})
    _coyote_paths_to_tcl(COPROCESSOR_PROVIDER_INIT_TCL_TCL ${COPROCESSOR_PROVIDER_INIT_TCL})

    # Python
    configure_file(${CYT_DIR}/scripts/cr_prjcts/write_hdl.py.in ${CMAKE_BINARY_DIR}/write_hdl.py)
    configure_file(${CYT_DIR}/scripts/impl/fix_bif.py.in ${CMAKE_BINARY_DIR}/fix_bif.py)

    # Base script. Append the processor-platform fragment only when enabled.
    configure_file(${CYT_DIR}/scripts/base.tcl.in ${CMAKE_BINARY_DIR}/base.tcl)
    if(EN_V80_R5_PLATFORM)
        configure_file(${CYT_DIR}/scripts/v80-r5-platform-base.tcl.in ${CMAKE_BINARY_DIR}/v80-r5-platform-base.tcl)
        file(READ ${CMAKE_BINARY_DIR}/v80-r5-platform-base.tcl v80_r5_platform_base)
        file(APPEND ${CMAKE_BINARY_DIR}/base.tcl "\n${v80_r5_platform_base}")
    endif()
    configure_file(
        ${CYT_DIR}/scripts/dyn/app_link_integrity.tcl
        ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
        COPYONLY
    )

    # HLS & SpinalHDL scripts
    configure_file(${CYT_DIR}/scripts/apps/comp_hls.tcl.in ${CMAKE_BINARY_DIR}/comp_hls.tcl)
    configure_file(${CYT_DIR}/scripts/apps/comp_spinal.tcl.in ${CMAKE_BINARY_DIR}/comp_spinal.tcl)

    # Python sim (unit-testing framework)
    configure_file(${CYT_DIR}/scripts/unit_test/__init__.in.py ${CMAKE_BINARY_DIR}/coyote_test/__init__.py)

    # Project creation scripts
    configure_file(${CYT_DIR}/scripts/cr_prjcts/cr_static.tcl.in ${CMAKE_BINARY_DIR}/cr_static.tcl)
    configure_file(${CYT_DIR}/scripts/cr_prjcts/cr_shell.tcl.in ${CMAKE_BINARY_DIR}/cr_shell.tcl)
    configure_file(${CYT_DIR}/scripts/cr_prjcts/cr_user.tcl.in ${CMAKE_BINARY_DIR}/cr_user.tcl)
    configure_file(${CYT_DIR}/scripts/cr_prjcts/cr_sim.tcl.in ${CMAKE_BINARY_DIR}/cr_sim.tcl)

    # Synthesis scripts
    configure_file(${CYT_DIR}/scripts/synth/synth_static.tcl.in ${CMAKE_BINARY_DIR}/synth_static.tcl)
    configure_file(${CYT_DIR}/scripts/synth/synth_shell.tcl.in ${CMAKE_BINARY_DIR}/synth_shell.tcl)
    configure_file(${CYT_DIR}/scripts/synth/synth_user.tcl.in ${CMAKE_BINARY_DIR}/synth_user.tcl)

    # Linking script
    configure_file(${CYT_DIR}/scripts/impl/link.tcl.in ${CMAKE_BINARY_DIR}/link.tcl)

    # Place-and-Route scripts
    configure_file(${CYT_DIR}/scripts/impl/pnr_shell.tcl.in ${CMAKE_BINARY_DIR}/pnr_shell.tcl)
    configure_file(${CYT_DIR}/scripts/impl/physical_stage.tcl.in ${CMAKE_BINARY_DIR}/physical_stage.tcl)
    if(EN_V80_R5_PLATFORM)
        configure_file(${CYT_DIR}/scripts/impl/export_platform.tcl.in ${CMAKE_BINARY_DIR}/export_platform.tcl)
        configure_file(${CYT_DIR}/scripts/checks/check_v80_r5_platform.tcl.in ${CMAKE_BINARY_DIR}/check_v80_r5_platform.tcl)
    endif()
    if(EN_V80_R5_PROVIDER)
        configure_file(${CYT_DIR}/scripts/checks/check_v80_r5_provider_project.tcl.in ${CMAKE_BINARY_DIR}/check_v80_r5_provider_project.tcl)
    endif()

    # Dynamic and app scripts
    if (FPGA_ARCH STREQUAL "versal")
        configure_file(${CYT_DIR}/scripts/dyn/flow_dyn_versal.tcl.in ${CMAKE_BINARY_DIR}/flow_dyn.tcl)
        configure_file(${CYT_DIR}/scripts/dyn/flow_dyn_link_versal.tcl.in ${CMAKE_BINARY_DIR}/flow_dyn_link.tcl)
    elseif(FPGA_ARCH STREQUAL "ultrascale_plus")
        configure_file(${CYT_DIR}/scripts/dyn/flow_dyn_ultrascale_plus.tcl.in ${CMAKE_BINARY_DIR}/flow_dyn.tcl)
        configure_file(${CYT_DIR}/scripts/dyn/flow_dyn_link_ultrascale_plus.tcl.in ${CMAKE_BINARY_DIR}/flow_dyn_link.tcl)
    else()
        message(FATAL_ERROR "Unsupported FPGA architecture.")
    endif()
    configure_file(${CYT_DIR}/scripts/dyn/flow_dyn_finalize.tcl.in ${CMAKE_BINARY_DIR}/flow_dyn_finalize.tcl)
    configure_file(${CYT_DIR}/scripts/dyn/flow_app_link.tcl.in ${CMAKE_BINARY_DIR}/flow_app_link.tcl)
    configure_file(${CYT_DIR}/scripts/dyn/flow_app.tcl.in ${CMAKE_BINARY_DIR}/flow_app.tcl)
    configure_file(${CYT_DIR}/scripts/dyn/synthesis_analysis.tcl.in ${CMAKE_BINARY_DIR}/synthesis_analysis.tcl)
    configure_file(${CYT_DIR}/scripts/dyn/timing_oracle.tcl.in ${CMAKE_BINARY_DIR}/timing_oracle.tcl)

    # Bitgen
    configure_file(${CYT_DIR}/scripts/impl/bitgen.tcl.in ${CMAKE_BINARY_DIR}/bitgen.tcl)

    # AMC firmware build wrapper (V80 + EN_AMC=1 only — but always generated so
    # invocations from bitgen.tcl have a valid path even when AMC is disabled;
    # it short-circuits with a no-op in that case).
    if (EN_AMC)
        configure_file(${CYT_DIR}/scripts/fw/build_amc.sh.in ${CMAKE_BINARY_DIR}/build_amc.sh @ONLY)
        # Make it executable
        execute_process(COMMAND chmod +x ${CMAKE_BINARY_DIR}/build_amc.sh)
    endif()

    # Export CMake config. Keep the disabled output byte-identical; the logical
    # co-processor contract is appended only when ports are present.
    configure_file(${CYT_DIR}/scripts/export.cmake.in ${CMAKE_BINARY_DIR}/export.cmake)
    if(N_COPROCESSOR_PORTS GREATER 0)
        configure_file(${CYT_DIR}/scripts/coprocessor-export.cmake.in ${CMAKE_BINARY_DIR}/coprocessor-export.cmake)
        file(READ ${CMAKE_BINARY_DIR}/coprocessor-export.cmake coprocessor_export)
        file(APPEND ${CMAKE_BINARY_DIR}/export.cmake "\n${coprocessor_export}")
    endif()
    if(EN_V80_R5_PLATFORM)
        configure_file(${CYT_DIR}/scripts/v80-r5-platform-export.cmake.in ${CMAKE_BINARY_DIR}/v80-r5-platform-export.cmake)
        file(READ ${CMAKE_BINARY_DIR}/v80-r5-platform-export.cmake v80_r5_platform_export)
        file(APPEND ${CMAKE_BINARY_DIR}/export.cmake "\n${v80_r5_platform_export}")
    endif()
endmacro()

# Generate dependency lists
macro(gen_dep_lists)
    MATH(EXPR NN_CONFIG "${N_CONFIG} - 1")
    MATH(EXPR NN_REGIONS "${N_REGIONS} - 1")

    # Project and synthesis source closures. These dependencies make edits to
    # existing RTL, constraints, application sources, or build templates
    # invalidate the owning synthesis checkpoint. Project generation remains a
    # target-level ordering dependency so an imported immutable DCP can still be
    # reused by staged package builds without timestamp coupling to a new stamp.
    _coyote_collect_files(DEP_PROJECT_INPUTS
        ${CMAKE_SOURCE_DIR}
        ${CYT_DIR}/cmake
        ${CYT_DIR}/scripts/apps
        ${CYT_DIR}/scripts/cr_prjcts
        ${CYT_DIR}/scripts/ip_inst
        ${CYT_DIR}/scripts/synth
        ${CYT_DIR}/hw/bd
        ${CYT_DIR}/hw/services
        ${CYT_DIR}/hw/templates
        ${CMAKE_BINARY_DIR}/CMakeCache.txt
    )
    _coyote_collect_files(DEP_SYNTH_GENERATION_INPUTS
        ${CYT_DIR}/hw/bd
        ${CYT_DIR}/hw/services
        ${CYT_DIR}/hw/templates
        ${CYT_DIR}/scripts/apps
        ${CYT_DIR}/scripts/ip_inst
        ${CYT_DIR}/scripts/cr_prjcts/write_hdl.py.in
        ${CMAKE_BINARY_DIR}/CMakeCache.txt
        ${CMAKE_BINARY_DIR}/base.tcl
    )
    _coyote_collect_files(DEP_SOURCE_SYNTH_STATIC
        ${CYT_DIR}/hw/hdl/pkg
        ${CYT_DIR}/hw/hdl/static
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/static/synth
        ${CYT_DIR}/scripts/cr_prjcts/cr_static.tcl.in
        ${CYT_DIR}/scripts/synth/synth_static.tcl.in
        ${CYT_DIR}/scripts/cr_prjcts/write_hdl.py.in
    )
    _coyote_collect_files(DEP_SOURCE_SYNTH_SHELL
        ${CYT_DIR}/hw/hdl/pkg
        ${CYT_DIR}/hw/hdl/shell
        ${CYT_DIR}/hw/hdl/mmu
        ${CYT_DIR}/hw/hdl/common
        ${CYT_DIR}/hw/hdl/stripe
        ${CYT_DIR}/hw/hdl/cdma
        ${CYT_DIR}/hw/hdl/network
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/shell/synth
        ${CYT_DIR}/scripts/cr_prjcts/cr_shell.tcl.in
        ${CYT_DIR}/scripts/synth/synth_shell.tcl.in
        ${CYT_DIR}/scripts/cr_prjcts/write_hdl.py.in
        ${EXTERNAL_DYNAMIC_SERVICE_SOURCES}
        ${EXTERNAL_DYNAMIC_SERVICE_INCLUDE_DIRS}
        ${EXTERNAL_DYNAMIC_SERVICE_INIT_TCL}
    )
    _coyote_collect_files(DEP_SOURCE_SYNTH_USER
        ${CYT_DIR}/hw/hdl/pkg
        ${CYT_DIR}/hw/hdl/user
        ${CYT_DIR}/hw/hdl/common
        ${CYT_DIR}/scripts/cr_prjcts/cr_user.tcl.in
        ${CYT_DIR}/scripts/synth/synth_user.tcl.in
        ${CYT_DIR}/scripts/cr_prjcts/write_hdl.py.in
        ${APPLICATION_SOURCE_DIRS}
    )

    if(NOT FPLAN_PATH STREQUAL "0" AND NOT EXISTS "${FPLAN_PATH}")
        message(FATAL_ERROR "Configured vFPGA floorplan does not exist: ${FPLAN_PATH}")
    endif()
    if(BUILD_SHELL AND EN_PR AND FPGA_ARCH STREQUAL "versal" AND FPLAN_PATH STREQUAL "0")
        message(FATAL_ERROR "Versal application-level PR shell builds require FPLAN_PATH")
    endif()
    _coyote_collect_files(DEP_IMPLEMENTATION_INPUTS
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/static/impl
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/shell/impl
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/dynamic/impl
        ${CYT_DIR}/hw/constraints/${FDEV_NAME}/fplan
        ${FPLAN_PATH}
        ${IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP}
    )
    set(DEP_STATIC_CHECKPOINT_INPUTS "")
    if(NOT BUILD_STATIC AND NOT BUILD_APP AND IMPLEMENTATION_PHASE STREQUAL "")
        if(FPGA_ARCH STREQUAL "versal" AND EN_PR)
            set(required_static_checkpoint
                "${STATIC_PATH}/static_synthed_${FDEV_NAME}_gen${PCIE_GEN}.dcp")
        elseif(FPGA_ARCH STREQUAL "versal")
            set(required_static_checkpoint
                "${STATIC_PATH}/static_routed_locked_${FDEV_NAME}_gen${PCIE_GEN}.dcp")
        else()
            set(required_static_checkpoint
                "${STATIC_PATH}/static_routed_locked_${FDEV_NAME}.dcp")
        endif()
        if(NOT EXISTS "${required_static_checkpoint}")
            message(FATAL_ERROR "Required static checkpoint does not exist: ${required_static_checkpoint}")
        endif()
        list(APPEND DEP_STATIC_CHECKPOINT_INPUTS "${required_static_checkpoint}")
    endif()

    # Synthesis
    set(DEP_DCP_LIST_SYNTH_STATIC ${CMAKE_BINARY_DIR}/checkpoints/static/static_synthed.dcp)
    set(DEP_DCP_LIST_SYNTH_SHELL ${CMAKE_BINARY_DIR}/checkpoints/shell/shell_synthed.dcp)
    set(DEP_DCP_LIST_SYNTH_USER  "")
    foreach(i RANGE ${NN_CONFIG})
        foreach(j RANGE ${NN_REGIONS})
            list(APPEND DEP_DCP_LIST_SYNTH_USER ${CMAKE_BINARY_DIR}/checkpoints/config_${i}/user_synthed_c${i}_${j}.dcp)
        endforeach() 
    endforeach()

    # Link
    set(DEP_DCP_LIST_LINK  ${CMAKE_BINARY_DIR}/checkpoints/shell_linked.dcp)

    # Compile
    if(EN_PR)
        # Nested DFX not supported on Versal devices; hence, pr_subdivide and pr_recombine are not available
        # For Versal devices, shell reconfiguration is explicitly disabled when application-level PR is enabled
        # The synthesised checkpoints and the vFPGA floorplans are linked and routed for each configuration
        # More details can be found in gen_targets and the script flow_dyn_versal.tcl
        if(BUILD_SHELL AND FPGA_ARCH STREQUAL "ultrascale_plus")
            # pnr_shell.tcl owns shell_routed.dcp; flow_dyn.tcl subsequently
            # subdivides it and owns shell_subdivided.dcp.
            set(DEP_DCP_LIST_COMP ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp)
        elseif(BUILD_APP)
            set(DEP_DCP_LIST_COMP ${SHELL_PATH}/checkpoints/shell_routed_locked.dcp)
            foreach(i RANGE ${NN_CONFIG})
                foreach(j RANGE ${NN_REGIONS})
                    list(APPEND DEP_DCP_LIST_COMP ${CMAKE_BINARY_DIR}/checkpoints/config_${i}/user_synthed_c${i}_${j}.dcp)
                endforeach()
            endforeach()
        else()
            set(DEP_DCP_LIST_COMP "")
        endif()
    else()
        set(DEP_DCP_LIST_COMP ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp)
    endif()
    set(DEP_DCP_COMP_COMPLETION "")
    if((BUILD_SHELL OR BUILD_STATIC) AND NOT (EN_PR AND FPGA_ARCH STREQUAL "versal"))
        set(DEP_DCP_COMP_COMPLETION ${CMAKE_BINARY_DIR}/checkpoints/shell_route_complete)
        if(BUILD_STATIC AND STATIC_LOCK)
            list(APPEND DEP_DCP_LIST_COMP ${CMAKE_BINARY_DIR}/checkpoints/static_routed_locked.dcp)
        endif()
    endif()

    # Dynamic
    # Declare every shell artifact owned by the dynamic flow, including the
    # locked checkpoint exported to later BUILD_APP invocations.
    set(DEP_DCP_LIST_DYN "")
    if(BUILD_SHELL)
        if(FPGA_ARCH STREQUAL "ultrascale_plus")
            list(APPEND DEP_DCP_LIST_DYN
                ${CMAKE_BINARY_DIR}/checkpoints/shell_subdivided.dcp
                ${CMAKE_BINARY_DIR}/checkpoints/shell_recombined.dcp
            )
        else()
            # Versal does not support subdivision/recombination; its dynamic
            # flow routes the complete shell around the application RPs.
            list(APPEND DEP_DCP_LIST_DYN ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp)
        endif()
        list(APPEND DEP_DCP_LIST_DYN ${CMAKE_BINARY_DIR}/checkpoints/shell_routed_locked.dcp)
    endif()
    foreach(i RANGE ${NN_CONFIG})
        list(APPEND DEP_DCP_LIST_DYN ${CMAKE_BINARY_DIR}/checkpoints/config_${i}/shell_routed_c${i}.dcp)
    endforeach()
    set(DEP_DCP_DYN_COMPLETION ${CMAKE_BINARY_DIR}/checkpoints/dynamic_route_complete)
    set(DEP_DCP_LIST_APP_LINK "")
    set(DEP_APP_LINK_EVIDENCE "")
    foreach(i RANGE ${NN_CONFIG})
        list(APPEND DEP_DCP_LIST_APP_LINK
            ${CMAKE_BINARY_DIR}/checkpoints/config_${i}/shell_linked_c${i}.dcp)
        list(APPEND DEP_APP_LINK_EVIDENCE
            ${CMAKE_BINARY_DIR}/reports/config_${i}/app_link_partition_pins_c${i}.json
            ${CMAKE_BINARY_DIR}/reports/config_${i}/app_link_integrity_c${i}.json
            ${CMAKE_BINARY_DIR}/reports/config_${i}/application_partition_drc.rpt)
        if(BUILD_APP AND NOT "${APP_REBUILD_REGIONS_TCL}" STREQUAL "")
            list(APPEND DEP_APP_LINK_EVIDENCE
                ${CMAKE_BINARY_DIR}/reports/config_${i}/app_retained_regions_link_c${i}.json)
        endif()
    endforeach()
    set(DEP_DCP_APP_LINK_COMPLETION ${CMAKE_BINARY_DIR}/checkpoints/app_link_complete)
    set(DEP_DCP_DYN_LINK_COMPLETION ${CMAKE_BINARY_DIR}/checkpoints/dynamic_link_complete)
    set(DEP_DCP_DYN_FINALIZE_COMPLETION ${CMAKE_BINARY_DIR}/checkpoints/dynamic_finalize_complete)

    # Fast synthesized-shell analysis
    set(DEP_SYNTHESIS_ANALYSIS ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/complete)

    # Timing oracle
    set(DEP_TIMING_ORACLE ${CMAKE_BINARY_DIR}/reports/timing_oracle/complete)
    if(FPGA_ARCH STREQUAL "versal")
        set(DEP_TIMING_ORACLE_INPUTS
            ${DEP_DCP_LIST_SYNTH_SHELL}
            ${DEP_DCP_LIST_SYNTH_USER}
            ${DEP_STATIC_CHECKPOINT_INPUTS}
            ${DEP_IMPLEMENTATION_INPUTS}
        )
    else()
        set(DEP_TIMING_ORACLE_INPUTS
            ${DEP_DCP_LIST_LINK}
            ${DEP_IMPLEMENTATION_INPUTS}
            ${DEP_STATIC_CHECKPOINT_INPUTS}
        )
    endif()

    # Bitgen
    if(BUILD_STATIC)
        if (FPGA_ARCH STREQUAL "ultrascale_plus")
            set(DEP_DCP_LIST_BGEN
                ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.bit
                ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
            )
        else()
            set(DEP_DCP_LIST_BGEN
                ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.pdi
                ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
            )
        endif()
    else()
        if(BUILD_SHELL)
            if (FPGA_ARCH STREQUAL "ultrascale_plus")
                set(DEP_DCP_LIST_BGEN
                    ${CMAKE_BINARY_DIR}/bitstreams/shell_top.bin
                    ${CMAKE_BINARY_DIR}/bitstreams/shell_top.ltx
                    ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.bit
                    ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
                )
            else()
                set(DEP_DCP_LIST_BGEN
                    ${CMAKE_BINARY_DIR}/bitstreams/shell_top.pdi
                    ${CMAKE_BINARY_DIR}/bitstreams/shell_top.ltx
                    ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.pdi
                    ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
                )
            endif()
        else()
            set(DEP_DCP_LIST_BGEN  "")
        endif()
        if(EN_PR)
            # PR bitgen writes deployable artifacts under bitstreams/. App-only
            # builds intentionally declare no full-shell output.
            set(DEP_DCP_LIST_BGEN "")
            if(BUILD_SHELL)
                if(FPGA_ARCH STREQUAL "ultrascale_plus")
                    list(APPEND DEP_DCP_LIST_BGEN
                        ${CMAKE_BINARY_DIR}/bitstreams/shell_top.bin
                        ${CMAKE_BINARY_DIR}/bitstreams/shell_top.ltx
                        ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.bit
                        ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
                    )
                else()
                    list(APPEND DEP_DCP_LIST_BGEN
                        ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.pdi
                        ${CMAKE_BINARY_DIR}/bitstreams/cyt_top.ltx
                    )
                endif()
            endif()

            if(FPGA_ARCH STREQUAL "ultrascale_plus")
                foreach(i RANGE ${NN_CONFIG})
                    foreach(j RANGE ${NN_REGIONS})
                        list(APPEND DEP_DCP_LIST_BGEN
                            ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/vfpga_c${i}_${j}.bin
                            ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/vfpga_c${i}_${j}.ltx
                        )
                    endforeach()
                endforeach()
            else()
                foreach(i RANGE ${NN_CONFIG})
                    foreach(j RANGE ${NN_REGIONS})
                        # An application implementing only some regions
                        # writes images only for those.
                        if(BUILD_APP AND NOT "${APP_REBUILD_REGIONS_TCL}" STREQUAL "")
                            string(REPLACE " " ";" _image_regions "${APP_REBUILD_REGIONS_TCL}")
                            if(NOT j IN_LIST _image_regions)
                                continue()
                            endif()
                        endif()
                        list(APPEND DEP_DCP_LIST_BGEN
                            ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/vfpga_c${i}_${j}.pdi
                            ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/vfpga_c${i}_${j}.ltx
                        )
                    endforeach()
                    if(BUILD_APP)
                        list(APPEND DEP_DCP_LIST_BGEN
                            ${CMAKE_BINARY_DIR}/reports/config_${i}/native_pr_verify.rpt)
                        if(NOT "${APP_REBUILD_REGIONS_TCL}" STREQUAL "")
                            list(APPEND DEP_DCP_LIST_BGEN
                                ${CMAKE_BINARY_DIR}/reports/config_${i}/app_retained_regions_c${i}.json)
                        endif()
                        if(APP_WRITE_FULL_IMAGE)
                            list(APPEND DEP_DCP_LIST_BGEN
                                ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/full_image/cyt_top.pdi
                                ${CMAKE_BINARY_DIR}/bitstreams/config_${i}/full_image/cyt_top.ltx)
                        endif()
                    endif()
                endforeach()
            endif()
        endif()
    endif()
    set(DEP_DCP_BGEN_COMPLETION ${CMAKE_BINARY_DIR}/bitstreams/complete)

endmacro()

# Legacy network-stack forks consume PMTU_BYTES rather than PMTU_RDMA.
# Isolate the alias so it cannot overwrite the shell's packetization exports.
function(_coyote_add_network_stack)
    set(PMTU_BYTES "${PMTU_RDMA}")
    add_subdirectory(${CYT_DIR}/hw/services/network ${CMAKE_BINARY_DIR}/network)
endfunction()

# Generate build targets
macro(gen_targets)
    # hw/services/network is the fpga-network-stack submodule. Raw Ethernet
    # bypasses network_stack entirely and instantiates none of its HLS cores, so
    # skip it there - otherwise an uninitialised submodule fails configuration
    # for a build that never needed it.
    if(EN_NET AND NOT EN_NET_RAW)
        if(NOT EXISTS ${CYT_DIR}/hw/services/network/CMakeLists.txt)
            message(FATAL_ERROR "hw/services/network is empty; the fpga-network-stack submodule is not "
                                "initialised. Run: git submodule update --init --recursive")
        endif()
        _coyote_add_network_stack()
        set(NET_SYNTH_CMD COMMAND make services)
    endif()

    if(COYOTE_HLS_REQUIRED)
        if(VITIS_HLS_MODE STREQUAL "vitis_hls")
            set(HLS_SYNTH_CMD COMMAND ${VITIS_HLS_BINARY} -f comp_hls.tcl)
        else()
            set(HLS_SYNTH_CMD COMMAND ${VITIS_HLS_BINARY} --tcl comp_hls.tcl --mode hls)
        endif()
    endif()
    if(LOAD_APPS)
        set(SPINAL_HDL_GEN_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/comp_spinal.tcl -notrace)
    endif()

    # Shell flow
    set(STATIC_PRJCT_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/cr_static.tcl -notrace)
    set(SHELL_PRJCT_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/cr_shell.tcl -notrace)
    set(APP_PRJCT_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/cr_user.tcl -notrace)
    set(SIM_PRJCT_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/cr_sim.tcl -notrace)

    set(SYNTH_CMD_STATIC  COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/synth_static.tcl -notrace)
    set(SYNTH_CMD_SHELL   COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/synth_shell.tcl -notrace)
    set(SYNTH_CMD_USER    COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/synth_user.tcl -notrace)

    set(LINK_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/link.tcl -notrace)

    set(COMP_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/pnr_shell.tcl -notrace)
    set(PHYSICAL_STAGE_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/physical_stage.tcl -notrace)

    set(DYN_LINK_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/flow_dyn_link.tcl -notrace)
    set(DYN_FINALIZE_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/flow_dyn_finalize.tcl -notrace)
    set(DYN_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/flow_dyn.tcl -notrace)
    set(APP_LINK_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/flow_app_link.tcl -notrace)
    set(APP_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/flow_app.tcl -notrace)
    set(SYNTHESIS_ANALYSIS_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/synthesis_analysis.tcl -notrace)
    set(TIMING_ORACLE_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/timing_oracle.tcl -notrace)
    
    set(BGEN_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/bitgen.tcl -notrace)
    if(EN_V80_R5_PLATFORM)
        set(PLATFORM_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/export_platform.tcl -notrace)
        set(PLATFORM_CHECK_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/check_v80_r5_platform.tcl -notrace)
    endif()
    if(EN_V80_R5_PROVIDER)
        set(PROVIDER_PROJECT_CHECK_CMD COMMAND ${VIVADO_BINARY} -mode tcl -source ${CMAKE_BINARY_DIR}/check_v80_r5_provider_project.tcl -notrace)
    endif()

    # Dependencies
    gen_dep_lists()

    # Sim
    # -----------------------------------
    add_custom_target(sim
        ${HLS_SYNTH_CMD}
        ${SPINAL_HDL_GEN_CMD}
        ${SIM_PRJCT_CMD}
    )
    # Compile DPI-C library for test bench
    add_subdirectory(${CYT_DIR}/sim/hw/dpi ${CMAKE_BINARY_DIR}/dpi)
    add_dependencies(sim sim_dpi_c)

    # Project
    # -----------------------------------
    set(PROJECT_STAMP ${CMAKE_BINARY_DIR}/.coyote_project.stamp)
    if(BUILD_STATIC)
        add_custom_command(
            OUTPUT ${PROJECT_STAMP}
            ${NET_SYNTH_CMD}
            ${HLS_SYNTH_CMD}
            ${SPINAL_HDL_GEN_CMD}
            ${STATIC_PRJCT_CMD}
            ${SHELL_PRJCT_CMD}
            ${APP_PRJCT_CMD}
            COMMAND ${CMAKE_COMMAND} -E touch ${PROJECT_STAMP}
            DEPENDS ${DEP_PROJECT_INPUTS}
        )
    elseif(BUILD_SHELL)
        add_custom_command(
            OUTPUT ${PROJECT_STAMP}
            ${NET_SYNTH_CMD}
            ${HLS_SYNTH_CMD}
            ${SPINAL_HDL_GEN_CMD}
            ${SHELL_PRJCT_CMD}
            ${APP_PRJCT_CMD}
            COMMAND ${CMAKE_COMMAND} -E touch ${PROJECT_STAMP}
            DEPENDS ${DEP_PROJECT_INPUTS}
        )
    elseif(BUILD_APP)
        add_custom_command(
            OUTPUT ${PROJECT_STAMP}
            ${HLS_SYNTH_CMD}
            ${SPINAL_HDL_GEN_CMD}
            ${APP_PRJCT_CMD}
            COMMAND ${CMAKE_COMMAND} -E touch ${PROJECT_STAMP}
            DEPENDS ${DEP_PROJECT_INPUTS}
        )
    endif()
    add_custom_target(project DEPENDS ${PROJECT_STAMP})

    # Synth
    # -----------------------------------
    add_custom_target(synth 
        DEPENDS ${DEP_DCP_LIST_SYNTH_USER}
    )
    add_dependencies(synth project)

    if(BUILD_APP)
        add_custom_command(
            OUTPUT ${DEP_DCP_LIST_SYNTH_USER}
            ${SYNTH_CMD_USER}
            DEPENDS
                ${DEP_SOURCE_SYNTH_USER}
                ${DEP_SYNTH_GENERATION_INPUTS}
                ${CMAKE_BINARY_DIR}/CMakeCache.txt
                ${CMAKE_BINARY_DIR}/cr_user.tcl
                ${CMAKE_BINARY_DIR}/synth_user.tcl
        )
    else()
        add_custom_command(
            OUTPUT ${DEP_DCP_LIST_SYNTH_USER}
            ${SYNTH_CMD_USER}
            DEPENDS
                ${DEP_DCP_LIST_SYNTH_SHELL}
                ${DEP_SOURCE_SYNTH_USER}
                ${DEP_SYNTH_GENERATION_INPUTS}
                ${CMAKE_BINARY_DIR}/CMakeCache.txt
                ${CMAKE_BINARY_DIR}/cr_user.tcl
                ${CMAKE_BINARY_DIR}/synth_user.tcl
        )

        if(BUILD_SHELL)
            add_custom_command(
                OUTPUT ${DEP_DCP_LIST_SYNTH_SHELL}
                ${SYNTH_CMD_SHELL}
                DEPENDS
                    ${DEP_SOURCE_SYNTH_SHELL}
                    ${DEP_SYNTH_GENERATION_INPUTS}
                    ${CMAKE_BINARY_DIR}/CMakeCache.txt
                    ${CMAKE_BINARY_DIR}/cr_shell.tcl
                    ${CMAKE_BINARY_DIR}/synth_shell.tcl
            )
        
        elseif(BUILD_STATIC)
            add_custom_command(
                OUTPUT ${DEP_DCP_LIST_SYNTH_SHELL}
                ${SYNTH_CMD_SHELL}
                DEPENDS
                    ${DEP_DCP_LIST_SYNTH_STATIC}
                    ${DEP_SOURCE_SYNTH_SHELL}
                    ${DEP_SYNTH_GENERATION_INPUTS}
                    ${CMAKE_BINARY_DIR}/CMakeCache.txt
                    ${CMAKE_BINARY_DIR}/cr_shell.tcl
                    ${CMAKE_BINARY_DIR}/synth_shell.tcl
            )

            add_custom_command(
                OUTPUT ${DEP_DCP_LIST_SYNTH_STATIC}
                ${SYNTH_CMD_STATIC}
                DEPENDS
                    ${DEP_SOURCE_SYNTH_STATIC}
                    ${DEP_SYNTH_GENERATION_INPUTS}
                    ${CMAKE_BINARY_DIR}/CMakeCache.txt
                    ${CMAKE_BINARY_DIR}/cr_static.tcl
                    ${CMAKE_BINARY_DIR}/synth_static.tcl
            )
        endif()
    endif()


    if(BUILD_SHELL OR BUILD_STATIC) 
        # Versal devices do not support nested DFX (shell subdivision and recombination);
        # therefore, the shell is not linked and routed with the default configuration (#0) when PR is enabled;
        # instead, we directly load synthesised DCPs and the floorplan, and run PnR for each configuration
        if (NOT (EN_PR AND FPGA_ARCH STREQUAL "versal") AND NOT IMMUTABLE_IMPLEMENTATION_STAGES)
            # Linking
            # -----------------------------------
            add_custom_target(link 
                DEPENDS ${DEP_DCP_LIST_LINK}
            )
            add_dependencies(link project)

            add_custom_command(
                OUTPUT ${DEP_DCP_LIST_LINK}
                ${LINK_CMD}
                DEPENDS
                    ${DEP_DCP_LIST_SYNTH_USER}
                    ${DEP_STATIC_CHECKPOINT_INPUTS}
                    ${DEP_IMPLEMENTATION_INPUTS}
                    ${CMAKE_BINARY_DIR}/base.tcl
                    ${CMAKE_BINARY_DIR}/link.tcl
            )

            # Shell place & route
            # -----------------------------------
            add_custom_target(shell 
                DEPENDS ${DEP_DCP_COMP_COMPLETION}
            )
            add_dependencies(shell project)

            add_custom_command(
                OUTPUT ${DEP_DCP_COMP_COMPLETION}
                BYPRODUCTS ${DEP_DCP_LIST_COMP}
                ${COMP_CMD}
                DEPENDS
                    ${DEP_DCP_LIST_LINK}
                    ${CMAKE_BINARY_DIR}/base.tcl
                    ${CMAKE_BINARY_DIR}/pnr_shell.tcl
            )
        endif()
    endif()

    # Fixed hardware platform
    # -----------------------------------
    if(EN_V80_R5_PROVIDER)
        add_custom_target(provider-project-design-check ${PROVIDER_PROJECT_CHECK_CMD})
        add_dependencies(provider-project-design-check project)
    endif()
    if(EN_V80_R5_PLATFORM)
        set(V80_R5_PLATFORM_XSA ${CMAKE_BINARY_DIR}/platform/cyt_top.xsa)
        add_custom_target(platform-design-check ${PLATFORM_CHECK_CMD})
        add_dependencies(platform-design-check project)
        add_custom_target(platform DEPENDS ${V80_R5_PLATFORM_XSA})
        add_custom_command(
            OUTPUT ${V80_R5_PLATFORM_XSA}
            ${PLATFORM_CMD}
            DEPENDS ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp
        )
    endif()

    # Config-0 dynamic link/finalize boundaries used by immutable shell packages.
    if(IMMUTABLE_IMPLEMENTATION_STAGES AND BUILD_SHELL AND EN_PR)
      if(IMPLEMENTATION_PHASE STREQUAL "")
        add_custom_target(dynamic_link DEPENDS ${DEP_DCP_DYN_LINK_COMPLETION})
        if(FPGA_ARCH STREQUAL "ultrascale_plus")
            set(DYNAMIC_LINK_INPUTS
                ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp
                ${DEP_DCP_LIST_SYNTH_SHELL}
                ${DEP_DCP_LIST_SYNTH_USER}
                ${DEP_IMPLEMENTATION_INPUTS})
            set(DYNAMIC_LINK_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/checkpoints/shell_subdivided.dcp
                ${CMAKE_BINARY_DIR}/checkpoints/config_0/shell_linked_c0.dcp)
        else()
            set(DYNAMIC_LINK_INPUTS
                ${DEP_DCP_LIST_SYNTH_SHELL}
                ${DEP_DCP_LIST_SYNTH_USER}
                ${DEP_STATIC_CHECKPOINT_INPUTS}
                ${DEP_IMPLEMENTATION_INPUTS})
            set(DYNAMIC_LINK_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/checkpoints/config_0/shell_linked_c0.dcp)
        endif()
        if(VALIDATE_REGION_LAYOUT)
            list(APPEND DYNAMIC_LINK_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/reports/config_0/application_partition_drc.rpt)
        endif()
        add_custom_command(
            OUTPUT ${DEP_DCP_DYN_LINK_COMPLETION}
            BYPRODUCTS ${DYNAMIC_LINK_BYPRODUCTS}
            ${DYN_LINK_CMD}
            DEPENDS
                ${DYNAMIC_LINK_INPUTS}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                ${CMAKE_BINARY_DIR}/flow_dyn_link.tcl
        )
      endif()

      if(IMPLEMENTATION_PHASE STREQUAL "finalize")
        add_custom_target(dynamic_finalize DEPENDS ${DEP_DCP_DYN_FINALIZE_COMPLETION})
        set(DYNAMIC_FINALIZE_BYPRODUCTS
            ${CMAKE_BINARY_DIR}/checkpoints/shell_routed_locked.dcp)
        if(FPGA_ARCH STREQUAL "ultrascale_plus")
            list(APPEND DYNAMIC_FINALIZE_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/checkpoints/shell_recombined.dcp)
        else()
            list(APPEND DYNAMIC_FINALIZE_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/checkpoints/shell_routed.dcp)
        endif()
        add_custom_command(
            OUTPUT ${DEP_DCP_DYN_FINALIZE_COMPLETION}
            BYPRODUCTS ${DYNAMIC_FINALIZE_BYPRODUCTS}
            ${DYN_FINALIZE_CMD}
            DEPENDS
                ${CMAKE_BINARY_DIR}/checkpoints/config_0/shell_routed_c0.dcp
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                ${CMAKE_BINARY_DIR}/flow_dyn_finalize.tcl
        )
      endif()
    endif()

    # BUILD_APP link-only boundary. This target never optimizes, places, routes,
    # validates, or emits an image.
    if(IMMUTABLE_IMPLEMENTATION_STAGES AND BUILD_APP AND IMPLEMENTATION_PHASE STREQUAL "")
        add_custom_target(app_link DEPENDS ${DEP_DCP_APP_LINK_COMPLETION})
        add_custom_command(
            OUTPUT ${DEP_DCP_APP_LINK_COMPLETION}
            BYPRODUCTS ${DEP_DCP_LIST_APP_LINK} ${DEP_APP_LINK_EVIDENCE}
            ${APP_LINK_CMD}
            DEPENDS
                ${DEP_DCP_LIST_COMP}
                ${DEP_IMPLEMENTATION_INPUTS}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                ${CMAKE_BINARY_DIR}/flow_app_link.tcl
        )
    endif()

    # Immutable physical phase. Unlike aggregate compatibility targets, this
    # target can only reopen its one declared predecessor and execute one phase.
    if(IMMUTABLE_IMPLEMENTATION_STAGES AND IMPLEMENTATION_PHASE MATCHES "^(opt|place|route|validate)$")
        add_custom_target(physical_stage DEPENDS ${IMPLEMENTATION_COMPLETION_PATH})
        set(PHYSICAL_STAGE_BYPRODUCTS
            ${IMPLEMENTATION_OUTPUT_DCP}
            ${IMPLEMENTATION_TELEMETRY_PATH})
        if(IMPLEMENTATION_PHASE STREQUAL "validate")
            set(_physical_report_prefix shell)
        else()
            set(_physical_report_prefix shell_${IMPLEMENTATION_PHASE})
        endif()
        list(APPEND PHYSICAL_STAGE_BYPRODUCTS
            ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_utilization${IMPLEMENTATION_REPORT_SUFFIX}.rpt
            ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_timing_summary${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
        if(IMPLEMENTATION_PHASE MATCHES "^(opt|place)$")
            list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_qor_assessment${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
        endif()
        if(IMPLEMENTATION_PHASE STREQUAL "place" AND FPGA_ARCH STREQUAL "versal")
            list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_congestion${IMPLEMENTATION_REPORT_SUFFIX}.rpt
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_complexity${IMPLEMENTATION_REPORT_SUFFIX}.rpt
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_logic_levels${IMPLEMENTATION_REPORT_SUFFIX}.rpt
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_high_fanout${IMPLEMENTATION_REPORT_SUFFIX}.rpt
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_diagnosis${IMPLEMENTATION_REPORT_SUFFIX}.json)
        endif()
        if(IMPLEMENTATION_PHASE MATCHES "^(route|validate)$")
            list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_route_status${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
        endif()
        if(IMPLEMENTATION_INCREMENTAL_MODE STREQUAL "reference" AND
           IMPLEMENTATION_PHASE MATCHES "^(place|route)$")
            list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                ${IMPLEMENTATION_REPORT_DIR}/${_physical_report_prefix}_incremental_reuse${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
        endif()
        if(IMPLEMENTATION_PHASE STREQUAL "validate")
            list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                ${IMPLEMENTATION_VALIDATION_SUMMARY}
                ${IMPLEMENTATION_REPORT_DIR}/shell_drc_bitstream_checks${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
            if(FPGA_ARCH STREQUAL "versal")
                list(APPEND PHYSICAL_STAGE_BYPRODUCTS
                    ${IMPLEMENTATION_REPORT_DIR}/shell_cpm_dma_interface_timing${IMPLEMENTATION_REPORT_SUFFIX}.rpt)
            endif()
        endif()
        add_custom_command(
            OUTPUT ${IMPLEMENTATION_COMPLETION_PATH}
            BYPRODUCTS ${PHYSICAL_STAGE_BYPRODUCTS}
            ${PHYSICAL_STAGE_CMD}
            DEPENDS
                ${IMPLEMENTATION_INPUT_DCP}
                ${IMPLEMENTATION_INCREMENTAL_REFERENCE_DCP}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/physical_stage.tcl
        )
    endif()

    # Resident-shell synthesis checkpoint and fast read-only analysis
    # -----------------------------------
    if(BUILD_SHELL)
        add_custom_target(shell_synthesis_checkpoint
            DEPENDS ${DEP_DCP_LIST_SYNTH_SHELL}
        )
        add_dependencies(shell_synthesis_checkpoint project)

        add_custom_target(synthesis_analysis
            DEPENDS ${DEP_SYNTHESIS_ANALYSIS}
        )
        add_dependencies(synthesis_analysis project)
        add_custom_command(
            OUTPUT ${DEP_SYNTHESIS_ANALYSIS}
            BYPRODUCTS
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/summary.json
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/check_timing.rpt
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/utilization.rpt
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/high_fanout_nets.rpt
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/setup_paths.rpt
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/hold_paths.rpt
                ${CMAKE_BINARY_DIR}/reports/synthesis_analysis/timing_summary.rpt
            ${SYNTHESIS_ANALYSIS_CMD}
            DEPENDS
                ${DEP_DCP_LIST_SYNTH_SHELL}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/synthesis_analysis.tcl
        )
    endif()

    # Predictive timing oracle
    # -----------------------------------
    if(BUILD_SHELL AND EN_PR)
        add_custom_target(timing_oracle
            DEPENDS ${DEP_TIMING_ORACLE}
        )
        add_dependencies(timing_oracle project)
        set(TIMING_ORACLE_BYPRODUCTS
            ${CMAKE_BINARY_DIR}/reports/timing_oracle/summary.json
            ${CMAKE_BINARY_DIR}/checkpoints/timing_oracle/shell_linked.dcp
            ${CMAKE_BINARY_DIR}/checkpoints/timing_oracle/shell_opted.dcp
            ${CMAKE_BINARY_DIR}/reports/timing_oracle/post_opt_qor_assessment.rpt)
        if(VALIDATE_REGION_LAYOUT)
            list(APPEND TIMING_ORACLE_BYPRODUCTS
                ${CMAKE_BINARY_DIR}/reports/timing_oracle/application_partition_drc.rpt)
        endif()
        add_custom_command(
            OUTPUT ${DEP_TIMING_ORACLE}
            BYPRODUCTS ${TIMING_ORACLE_BYPRODUCTS}
            ${TIMING_ORACLE_CMD}
            DEPENDS
                ${DEP_TIMING_ORACLE_INPUTS}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                ${CMAKE_BINARY_DIR}/timing_oracle.tcl
        )
    endif()

    # Bitgen
    # -----------------------------------
    add_custom_target(bitgen 
        DEPENDS ${DEP_DCP_BGEN_COMPLETION}
    )
    add_dependencies(bitgen project)

    if(EN_PR)
        add_custom_command(
            OUTPUT ${DEP_DCP_BGEN_COMPLETION}
            BYPRODUCTS ${DEP_DCP_LIST_BGEN}
            ${BGEN_CMD}
            DEPENDS
                ${DEP_DCP_LIST_DYN}
                ${DEP_DCP_DYN_COMPLETION}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                ${CMAKE_BINARY_DIR}/bitgen.tcl
                ${CMAKE_BINARY_DIR}/fix_bif.py
        )

        if(NOT IMMUTABLE_IMPLEMENTATION_STAGES)
        add_custom_target(app
            DEPENDS ${DEP_DCP_DYN_COMPLETION}
        )
        add_dependencies(app project)

        if(BUILD_APP)
            add_custom_command(
                OUTPUT ${DEP_DCP_DYN_COMPLETION}
                BYPRODUCTS ${DEP_DCP_LIST_DYN}
                ${APP_CMD}
                DEPENDS
                    ${DEP_DCP_LIST_COMP}
                    ${DEP_DCP_COMP_COMPLETION}
                    ${DEP_IMPLEMENTATION_INPUTS}
                    ${CMAKE_BINARY_DIR}/base.tcl
                    ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                    ${CMAKE_BINARY_DIR}/flow_app.tcl
            )
        else()
            # On UltraScale+ devices (which support nested DFX), the partial vFPGA bitstreams are 
            # generated by subdividing the full routed shell and running PnR on for each vFPGA configuration
            if(FPGA_ARCH STREQUAL "ultrascale_plus")
                add_custom_command(
                    OUTPUT ${DEP_DCP_DYN_COMPLETION}
                    BYPRODUCTS ${DEP_DCP_LIST_DYN}
                    ${DYN_CMD}
                    DEPENDS
                        ${DEP_DCP_LIST_COMP}
                        ${DEP_DCP_COMP_COMPLETION}
                        ${DEP_IMPLEMENTATION_INPUTS}
                        ${CMAKE_BINARY_DIR}/base.tcl
                        ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                        ${CMAKE_BINARY_DIR}/flow_dyn.tcl
                )
            # Versal devices, however, do not support nested DFX, and as such, no shell subdivision/recombination
            # Therefore, the shell is not linked and routed; instead, it loads the synthesised DCPs for the
            # static layer, the shell and the vFPGAs, as well as the floorplans and runs PnR for each configuration
            elseif(FPGA_ARCH STREQUAL "versal")
                set(DYNAMIC_ROUTE_BYPRODUCTS ${DEP_DCP_LIST_DYN})
                if(VALIDATE_REGION_LAYOUT)
                    list(APPEND DYNAMIC_ROUTE_BYPRODUCTS
                        ${CMAKE_BINARY_DIR}/reports/config_0/application_partition_drc.rpt)
                endif()
                add_custom_command(
                    OUTPUT ${DEP_DCP_DYN_COMPLETION}
                    BYPRODUCTS ${DYNAMIC_ROUTE_BYPRODUCTS}
                    ${DYN_CMD}
                    DEPENDS
                        ${DEP_DCP_LIST_SYNTH_SHELL}
                        ${DEP_DCP_LIST_SYNTH_USER}
                        ${DEP_STATIC_CHECKPOINT_INPUTS}
                        ${DEP_IMPLEMENTATION_INPUTS}
                        ${CMAKE_BINARY_DIR}/base.tcl
                        ${CMAKE_BINARY_DIR}/app_link_integrity.tcl
                        ${CMAKE_BINARY_DIR}/flow_dyn.tcl
                )
            else()
                message(FATAL_ERROR "Unsupported FPGA architecture.")
            endif()
        endif()
        endif()
    else()
        add_custom_command(
            OUTPUT ${DEP_DCP_BGEN_COMPLETION}
            BYPRODUCTS ${DEP_DCP_LIST_BGEN}
            ${BGEN_CMD}
            DEPENDS
                ${DEP_DCP_LIST_COMP}
                ${DEP_DCP_COMP_COMPLETION}
                ${CMAKE_BINARY_DIR}/base.tcl
                ${CMAKE_BINARY_DIR}/bitgen.tcl
                ${CMAKE_BINARY_DIR}/fix_bif.py
        )
    endif()

endmacro()

# Create build
macro(create_hw)
    _validate_external_dynamic_service()

    # Network services and configured user HLS kernels genuinely require the
    # HLS frontend. Pure RTL/SpinalHDL projects remain Vivado-only.
    if((EN_NET AND NOT EN_NET_RAW) OR COYOTE_HLS_REQUIRED)
        find_package(VitisHLS REQUIRED)
        if(NOT VITIS_HLS_FOUND)
            message(FATAL_ERROR "Vitis HLS not found for a configuration that requires HLS generation.")
        endif()
    else()
        set(VITIS_HLS 0)
        set(VITIS_HLS_FOUND FALSE)
        set(VITIS_HLS_MODE "")
        set(VITIS_HLS_BINARY "")
    endif()

    gen_scripts()
    gen_targets()

endmacro()
