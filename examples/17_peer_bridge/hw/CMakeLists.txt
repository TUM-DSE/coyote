######################################################################################
# Coyote Example 17: peer link host bridge [Hardware]
#
# A resident service bridges host stream 0 to the Aurora 64B/66B peer link on a
# V80 QSFP cage and timestamps every transmitted and received frame on one
# clock. With a QShell (or any other) peer at the far end of the cable, the host
# measures the far end's round trip without PCIe on the measured path.
#
# Flat build (BUILD_STATIC=1, EN_SHELL_PBLOCK=0): the GTM quad and the transport
# stay resident in the shell, and the cage's pins are top-level ports.
######################################################################################

cmake_minimum_required(VERSION 3.15)
if(NOT DEFINED CYT_DIR)
    set(CYT_DIR ${CMAKE_SOURCE_DIR}/../../../)
endif()
list(APPEND CMAKE_MODULE_PATH "${CYT_DIR}/cmake")
find_package(CoyoteHW REQUIRED)

project(example_17_peer_bridge)
message("*** Coyote Example 17: peer link host bridge [Hardware] ***")

set(FDEV_NAME "v80")
set(N_REGIONS 1)
set(N_CONFIG 1)
set(EN_STRM 1)
set(N_STRM_AXI 1)
set(EN_MEM 0)
set(EN_RDMA 0)
set(EN_TCP 0)
set(EN_NET_0 0)
set(EN_NET_1 0)

set(EN_PEER 1)
set(PEER_BACKEND "aurora_gtm")
set(PEER_QSFP 3 CACHE STRING "V80 QSFP cage of the peer link")
# The service moves host data without per-vFPGA descriptors.
set(EN_USER_HOST_FORWARD 1)

set(BUILD_STATIC 1)
set(BUILD_SHELL 0)
set(BUILD_APP 0)
set(EN_SHELL_PBLOCK 0)
set(EN_PR 0)
set(BUILD_OPT 1)

register_dynamic_service(
    NAME peer-host-bridge
    TOP peer_host_bridge
    ABI peer-host-bridge-1
    CONTROL_ABI peer-host-bridge-control-1
    PEER_ENDPOINTS
    SOURCES "${CMAKE_CURRENT_SOURCE_DIR}/src/hdl/peer_host_bridge.sv"
)

validation_checks_hw()

load_apps (
    VFPGA_C0_0 "src/app"
)

create_hw()
