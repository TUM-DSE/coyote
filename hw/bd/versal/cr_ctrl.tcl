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
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.
######################################################################################

# Map a global control-MI index to its BD interface-pin path. Without cascade
# (ic0_mi <= 16) all MIs live on the single axi_interconnect_0. With cascade,
# global index g lands on leaf (g / max_mi), local MI (g % max_mi).
proc cyt_ctrl_mi_pin { g cascade max_mi } {
    if {$cascade} {
        return [format "axi_ic_leaf_%d/M%02d_AXI" [expr {$g / $max_mi}] [expr {$g % $max_mi}]]
    }
    return [format "axi_interconnect_0/M%02d_AXI" $g]
}

# Shell ctrl layer
proc cr_bd_design_ctrl { parentCell } {
  upvar #0 cfg cnfg

  set design_name design_ctrl
  set app_reset_copies [expr {[info exists cnfg(en_app_reset_copies)] && $cnfg(en_app_reset_copies) == 1}]
  # R5 provider request window leg (512-bit), routed only when EN_V80_R5_PROVIDER_REQUEST_ROUTE is set.
  set r5_window_route [expr {[info exists cnfg(en_v80_r5_provider_request_route)] && $cnfg(en_v80_r5_provider_request_route) eq 1}]
  if {$app_reset_copies && ($cnfg(n_reg) < 1 || $cnfg(n_reg) > 15)} {
    error "Independent application resets require 1..15 regions"
  }

  common::send_msg_id "BD_TCL-003" "INFO" "Currently there is no design <$design_name> in project, so creating one..."

  create_bd_design $design_name

########################################################################################################
########################################################################################################
# SHELL CTRL
########################################################################################################
########################################################################################################

########################################################################################################
# CHECK IPs
########################################################################################################
    set bCheckIPs 1
    set bCheckIPsPassed 1

    if { $bCheckIPs == 1 } {
        set list_check_ips "\ 
        xilinx.com:ip:smartconnect:1.0\
        xilinx.com:ip:clk_wiz:6.0\
        xilinx.com:ip:axi_dbg_hub:2.0\
        "

        set list_ips_missing ""
        common::send_msg_id "BD_TCL-006" "INFO" "Checking if the following IPs exist in the project's IP catalog: $list_check_ips ."

        foreach ip_vlnv $list_check_ips {
          set ip_obj [get_ipdefs -all $ip_vlnv]
          if { $ip_obj eq "" } {
              lappend list_ips_missing $ip_vlnv
          }
        }

        if { $list_ips_missing ne "" } {
          catch {common::send_msg_id "BD_TCL-115" "ERROR" "The following IPs are not found in the IP Catalog:\n  $list_ips_missing\n\nResolution: Please add the repository containing the IP(s) to the project." }
          set bCheckIPsPassed 0
        }
    }

    if { $bCheckIPsPassed != 1 } {
      common::send_msg_id "BD_TCL-1003" "WARNING" "Will not continue with creation of design due to the error(s) above."
      return 3
    }

########################################################################################################
# Create interface ports
########################################################################################################
  
  # Shell config
  set axi_cnfg [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 axi_cnfg ]
  set_property -dict [ list \
    CONFIG.ADDR_WIDTH {64} \
    CONFIG.DATA_WIDTH {64} \
    CONFIG.PROTOCOL {AXI4LITE} \
  ] $axi_cnfg

  # Host BAR accesses arrive as 32- or 64-bit transfers on this 512-bit AXI
  # interface. Advertise narrow-transfer support so the AXI-to-AXI-Lite width
  # converter preserves both dword lanes and their response status.
  set axi_main [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 axi_main ]
  set_property -dict [list \
    CONFIG.MAX_BURST_LENGTH {16} \
    CONFIG.ID_WIDTH {6} \
    CONFIG.NUM_WRITE_OUTSTANDING {8} \
    CONFIG.NUM_READ_OUTSTANDING {8} \
    CONFIG.SUPPORTS_NARROW_BURST {1} \
    CONFIG.ADDR_WIDTH {64} \
    CONFIG.PROTOCOL {AXI4} \
    CONFIG.DATA_WIDTH {512} \
    CONFIG.NUM_READ_THREADS {2} \
    CONFIG.NUM_WRITE_THREADS {2} \
  ] $axi_main

  # R5 provider request window (512-bit AXI4, region 0 provider). Like the other control-plane
  # masters it carries no ID, QoS or region sidebands: its ID width comes from the control crossbar
  # MI and is read-only here. ID_WIDTH is therefore not set; setting it made set_property -dict stop
  # before HAS_QOS and HAS_REGION, which left those sidebands on the port.
  if {$r5_window_route} {
    set axi_r5_window [ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 axi_r5_window ]
    set_property -dict [ list \
      CONFIG.ADDR_WIDTH {64} \
      CONFIG.DATA_WIDTH {512} \
      CONFIG.HAS_BRESP {1} \
      CONFIG.HAS_BURST {1} \
      CONFIG.HAS_CACHE {1} \
      CONFIG.HAS_LOCK {1} \
      CONFIG.HAS_PROT {1} \
      CONFIG.HAS_QOS {0} \
      CONFIG.HAS_REGION {0} \
      CONFIG.HAS_RRESP {1} \
      CONFIG.HAS_WSTRB {1} \
      CONFIG.NUM_READ_OUTSTANDING {8} \
      CONFIG.NUM_WRITE_OUTSTANDING {8} \
      CONFIG.PROTOCOL {AXI4} \
      CONFIG.READ_WRITE_MODE {READ_WRITE} \
    ] $axi_r5_window
  }

  # Debug Hub IP control
  if {$cnfg(en_pr) eq 0} {
    set axi_debug_hub [ create_bd_intf_port -mode Slave -vlnv xilinx.com:interface:aximm_rtl:1.0 axi_debug_hub ]
    set_property -dict [ list \
      CONFIG.ADDR_WIDTH {64} \
      CONFIG.DATA_WIDTH {128} \
      CONFIG.ID_WIDTH {2} \
      CONFIG.PROTOCOL {AXI4} \
    ] $axi_debug_hub
  }

  # Dynamic control
  for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {    
    set cmd "set axi_ctrl_$i \[ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 axi_ctrl_$i ]
            set_property -dict \[ list \
            CONFIG.ADDR_WIDTH {64} \
            CONFIG.DATA_WIDTH {64} \
            CONFIG.PROTOCOL {AXI4LITE} \
            ] \$axi_ctrl_$i"
    eval $cmd
  }

  # AVX control
  if {$cnfg(en_avx) eq 1} {
    for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {    
      set cmd "set axim_ctrl_$i \[ create_bd_intf_port -mode Master -vlnv xilinx.com:interface:aximm_rtl:1.0 axim_ctrl_$i ]
              set_property -dict \[ list \
                CONFIG.ADDR_WIDTH {64} \
                CONFIG.DATA_WIDTH {256} \
                CONFIG.HAS_BRESP {1} \
                CONFIG.HAS_BURST {1} \
                CONFIG.HAS_CACHE {1} \
                CONFIG.HAS_LOCK {1} \
                CONFIG.HAS_PROT {1} \
                CONFIG.HAS_QOS {0} \
                CONFIG.HAS_REGION {0} \
                CONFIG.HAS_RRESP {1} \
                CONFIG.HAS_WSTRB {1} \
                CONFIG.NUM_READ_OUTSTANDING {8} \
                CONFIG.NUM_WRITE_OUTSTANDING {8} \
                CONFIG.PROTOCOL {AXI4} \
                CONFIG.READ_WRITE_MODE {READ_WRITE} \
              ] \$axim_ctrl_$i"
      eval $cmd
    }
  }

########################################################################################################
# Create ports
########################################################################################################
  
  # Host reset
  set xresetn [ create_bd_port -dir I -type rst xresetn ]

  # Input clock from the static layer
  set xclk [ create_bd_port -dir I -type clk xclk ] 
  if {$cnfg(en_pr) eq 0} {
    set cmd "set_property -dict \[ list \
      CONFIG.FREQ_HZ $cnfg(sclk_f)000000 \
      CONFIG.ASSOCIATED_BUSIF {axi_main:axi_debug_hub} \
      CONFIG.ASSOCIATED_RESET {xresetn} \
    ] \$xclk"
  } else {
    set cmd "set_property -dict \[ list \
      CONFIG.FREQ_HZ $cnfg(sclk_f)000000 \
      CONFIG.ASSOCIATED_BUSIF {axi_main} \
      CONFIG.ASSOCIATED_RESET {xresetn} \
    ] \$xclk"
  }
  eval $cmd
  
  # Shell reset and optional same-cycle application reset vector.
  set aresetn [ create_bd_port -dir O -type rst aresetn ]

  # Shell clock
  set cmd "set aclk \[ create_bd_port -dir O -type clk aclk ]
            set_property -dict \[ list \
            CONFIG.ASSOCIATED_BUSIF {axi_cnfg"
            for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
                append cmd ":axi_ctrl_$i"
            }
            if {$cnfg(en_avx) eq 1} {
                for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
                    append cmd ":axim_ctrl_$i"
                }
            }
            if {$r5_window_route} {
                append cmd ":axi_r5_window"
            }
            append cmd "} \
              CONFIG.ASSOCIATED_RESET {aresetn} \
  ] \$aclk"
  eval $cmd

  # Net reset
  set nresetn [ create_bd_port -dir O -type rst nresetn ]

  # Net clock
  set cmd "set nclk \[ create_bd_port -dir O -type clk nclk ]
            set_property -dict \[ list \
            CONFIG.ASSOCIATED_RESET {nresetn} \
  ] \$nclk"
  eval $cmd

  # User reset
  set uresetn [ create_bd_port -dir O -type rst uresetn ]

  # User clock
  set cmd "set uclk \[ create_bd_port -dir O -type clk uclk ]
            set_property -dict \[ list \
            CONFIG.ASSOCIATED_RESET {uresetn} \
  ] \$uclk"
  eval $cmd

  if {$app_reset_copies} {
    set app_reset_clock [expr {$cnfg(en_uclk) ? "uclk" : "aclk"}]
    set app_reset_normal [expr {$cnfg(en_uclk) ? "uresetn" : "aresetn"}]
    set app_reset_ip [expr {$cnfg(en_uclk) ? "proc_sys_reset_u" : "proc_sys_reset_a"}]
    set app_aresetn [create_bd_port -dir O -type rst -from [expr {$cnfg(n_reg)-1}] -to 0 app_aresetn]
    set_property CONFIG.POLARITY ACTIVE_LOW $app_aresetn
    set_property CONFIG.ASSOCIATED_CLOCK $app_reset_clock $app_aresetn
    set_property CONFIG.ASSOCIATED_RESET "${app_reset_normal}:app_aresetn" [get_bd_ports $app_reset_clock]
  }

  # Locked and reset
  create_bd_port -dir O -type rst lckresetn
  create_bd_port -dir I -type rst sys_reset
  set_property CONFIG.POLARITY ACTIVE_HIGH [get_bd_ports sys_reset]

########################################################################################################
# Create interconnect and components
########################################################################################################
  
  # AXI interconnect (control crossbar).
  #
  # A single SmartConnect caps at 16 MI in high-performance mode, so once the
  # control fan-out (ic0_mi) exceeds 16 we CASCADE: the root SmartConnect keeps
  # the xclk->aclk crossing (S00=axi_main on xclk, its MIs on aclk) and drives
  # one leaf SmartConnect per group of <=16 MIs. The leaves are single-clock
  # (aclk) and carry the actual control ports. Address routing through the tree
  # is derived automatically from the /axi_main address segments (unchanged).
  if {$cnfg(en_avx) eq 1} {
    set ic0_mi [expr {2*$cnfg(n_reg) + 1}]
  } else {
    set ic0_mi [expr {$cnfg(n_reg) + 1}]
  }
  # The request-window leg takes the last global MI.
  set g_r5_window $ic0_mi
  if {$r5_window_route} {
    incr ic0_mi
  }

  set ctrl_max_mi 16
  set ctrl_cascade [expr {$ic0_mi > $ctrl_max_mi}]
  if {$ctrl_cascade} {
    set ctrl_n_leaf [expr {($ic0_mi + $ctrl_max_mi - 1) / $ctrl_max_mi}]
    set root_mi $ctrl_n_leaf
  } else {
    set ctrl_n_leaf 0
    set root_mi $ic0_mi
  }

  set axi_interconnect_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_interconnect_0 ]
  set cmd "set_property -dict \[list \
    CONFIG.NUM_CLKS {2} \
    CONFIG.NUM_MI {$root_mi} \
    CONFIG.NUM_SI {1} \
  ] \[get_bd_cells axi_interconnect_0]"
  eval $cmd
  set_property CONFIG.ADVANCED_PROPERTIES {__experimental_features__ {disable_low_area_mode 1} __view__ {functional {S00_Entry {SUPPORTS_WRAP 1 SUPPORTS_NARROW_BURST 1}}}} $axi_interconnect_0

  # Leaf SmartConnects (single aclk domain), <=16 MI each.
  if {$ctrl_cascade} {
    common::send_msg_id "CYT_CTRL-01" "INFO" \
      "Control crossbar cascaded: $ic0_mi MIs across $ctrl_n_leaf leaf SmartConnects (16-MI SmartConnect limit)"
    for {set k 0} {$k < $ctrl_n_leaf} {incr k} {
      set rem [expr {$ic0_mi - $k * $ctrl_max_mi}]
      set lmi [expr {$rem > $ctrl_max_mi ? $ctrl_max_mi : $rem}]
      create_bd_cell -type ip -vlnv xilinx.com:ip:smartconnect:1.0 axi_ic_leaf_$k
      set cmd "set_property -dict \[list \
        CONFIG.NUM_CLKS {1} \
        CONFIG.NUM_MI {$lmi} \
        CONFIG.NUM_SI {1} \
      ] \[get_bd_cells axi_ic_leaf_$k]"
      eval $cmd
    }
  }
  
  # Clocking
  create_bd_cell -type ip -vlnv xilinx.com:ip:clk_wizard:1.0 clk_wiz_0
  set cmd "set_property -dict \[list \
    CONFIG.CLKOUT_DRIVES {BUFG,BUFG,BUFG} \
    CONFIG.CLKOUT_REQUESTED_OUT_FREQUENCY {[expr {$cnfg(aclk_f)}],[expr {$cnfg(nclk_f)}],[expr {$cnfg(uclk_f)}]} \
    CONFIG.CLKOUT_USED {true,true,true} \
    CONFIG.PRIM_IN_FREQ {[expr {$cnfg(sclk_f)}]} \
    CONFIG.PRIM_SOURCE {No_Buffer} \
    CONFIG.USE_PHASE_ALIGNMENT {true} \
    CONFIG.USE_LOCKED {true} \
    CONFIG.USE_RESET {true} \
  ] \[get_bd_cells clk_wiz_0]"
  eval $cmd

  # Reset controllers
  create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_a
  create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_n
  create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_u
  if {$app_reset_copies} {
    set reset_outputs [expr {$cnfg(n_reg) + 1}]
    set_property CONFIG.C_NUM_PERP_ARESETN $reset_outputs [get_bd_cells $app_reset_ip]
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 app_reset_normal_slice
    set_property -dict [list CONFIG.DIN_WIDTH $reset_outputs CONFIG.DIN_FROM 0 CONFIG.DIN_TO 0 CONFIG.DOUT_WIDTH 1] [get_bd_cells app_reset_normal_slice]
    create_bd_cell -type ip -vlnv xilinx.com:ip:xlslice:1.0 app_reset_regions_slice
    set_property -dict [list CONFIG.DIN_WIDTH $reset_outputs CONFIG.DIN_FROM [expr {$reset_outputs-1}] CONFIG.DIN_TO 1 CONFIG.DOUT_WIDTH $cnfg(n_reg)] [get_bd_cells app_reset_regions_slice]
  }

  # Debug Hub IP. Its reset also resets every debug core attached to it, so it
  # comes from a synchroniser in the shell, which placement can replicate,
  # rather than from the static region's register.
  if {$cnfg(en_pr) eq 0} {
    set axi_dbg_hub_0 [ create_bd_cell -type ip -vlnv xilinx.com:ip:axi_dbg_hub:2.0 axi_dbg_hub_0 ]
    create_bd_cell -type ip -vlnv xilinx.com:ip:proc_sys_reset:5.0 proc_sys_reset_d
  }

########################################################################################################
# Create interface connections
########################################################################################################
  
  # axi_main -> root SI
  connect_bd_intf_net -intf_net axi_interconnect_0_S00_AXI [get_bd_intf_ports axi_main] [get_bd_intf_pins axi_interconnect_0/S00_AXI]

  # root MIs -> leaf SIs (cascade only)
  if {$ctrl_cascade} {
    for {set k 0} {$k < $ctrl_n_leaf} {incr k} {
      connect_bd_intf_net [get_bd_intf_pins axi_interconnect_0/M[format %02d $k]_AXI] [get_bd_intf_pins axi_ic_leaf_$k/S00_AXI]
    }
  }

  # Global MI index 0 = axi_cnfg; then per-region control ports. cyt_ctrl_mi_pin
  # resolves each global index to the root (non-cascade) or the right leaf MI.
  connect_bd_intf_net [get_bd_intf_ports axi_cnfg] [get_bd_intf_pins [cyt_ctrl_mi_pin 0 $ctrl_cascade $ctrl_max_mi]]

  if {$cnfg(en_avx) eq 1} {
    for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
      set g [expr {$i*2 + 1}]
      connect_bd_intf_net [get_bd_intf_ports axi_ctrl_$i]  [get_bd_intf_pins [cyt_ctrl_mi_pin $g $ctrl_cascade $ctrl_max_mi]]
      set g [expr {$i*2 + 2}]
      connect_bd_intf_net [get_bd_intf_ports axim_ctrl_$i] [get_bd_intf_pins [cyt_ctrl_mi_pin $g $ctrl_cascade $ctrl_max_mi]]
    }
  } else {
    for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
      set g [expr {$i + 1}]
      connect_bd_intf_net [get_bd_intf_ports axi_ctrl_$i] [get_bd_intf_pins [cyt_ctrl_mi_pin $g $ctrl_cascade $ctrl_max_mi]]
    }
  }

  if {$r5_window_route} {
    connect_bd_intf_net [get_bd_intf_ports axi_r5_window] [get_bd_intf_pins [cyt_ctrl_mi_pin $g_r5_window $ctrl_cascade $ctrl_max_mi]]
  }

  if {$cnfg(en_pr) eq 0} {
    connect_bd_intf_net [get_bd_intf_ports axi_debug_hub] [get_bd_intf_pins axi_dbg_hub_0/S_AXI]
  }

########################################################################################################
# Create port connections
########################################################################################################
  connect_bd_net [get_bd_ports xclk] [get_bd_pins axi_interconnect_0/aclk]
  connect_bd_net [get_bd_ports xresetn] [get_bd_pins axi_interconnect_0/aresetn]
  
  if {$cnfg(en_pr) eq 0} {
    connect_bd_net [get_bd_ports xclk] [get_bd_pins axi_dbg_hub_0/aclk] [get_bd_pins proc_sys_reset_d/slowest_sync_clk]
    connect_bd_net [get_bd_ports xresetn] [get_bd_pins proc_sys_reset_d/ext_reset_in]
    connect_bd_net [get_bd_pins proc_sys_reset_d/peripheral_aresetn] [get_bd_pins axi_dbg_hub_0/aresetn]
  }

  connect_bd_net [get_bd_ports xclk] [get_bd_pins clk_wiz_0/clk_in1]
  connect_bd_net [get_bd_ports nclk] [get_bd_pins clk_wiz_0/clk_out2]
  connect_bd_net [get_bd_ports uclk] [get_bd_pins clk_wiz_0/clk_out3]
  connect_bd_net [get_bd_pins proc_sys_reset_a/slowest_sync_clk] [get_bd_pins clk_wiz_0/clk_out1]
  connect_bd_net [get_bd_pins proc_sys_reset_n/slowest_sync_clk] [get_bd_pins clk_wiz_0/clk_out2]
  connect_bd_net [get_bd_pins proc_sys_reset_u/slowest_sync_clk] [get_bd_pins clk_wiz_0/clk_out3]
  if {$app_reset_copies && !$cnfg(en_uclk)} {
    connect_bd_net [get_bd_ports aresetn] [get_bd_pins app_reset_normal_slice/Dout]
  } else {
    connect_bd_net [get_bd_ports aresetn] [get_bd_pins proc_sys_reset_a/peripheral_aresetn]
  }
  connect_bd_net [get_bd_ports nresetn] [get_bd_pins proc_sys_reset_n/peripheral_aresetn]
  if {$app_reset_copies && $cnfg(en_uclk)} {
    connect_bd_net [get_bd_ports uresetn] [get_bd_pins app_reset_normal_slice/Dout]
  } else {
    connect_bd_net [get_bd_ports uresetn] [get_bd_pins proc_sys_reset_u/peripheral_aresetn]
  }
  if {$app_reset_copies} {
    connect_bd_net [get_bd_pins $app_reset_ip/peripheral_aresetn] [get_bd_pins app_reset_normal_slice/Din] [get_bd_pins app_reset_regions_slice/Din]
    connect_bd_net [get_bd_pins app_reset_regions_slice/Dout] [get_bd_ports app_aresetn]
  }
  connect_bd_net [get_bd_ports xresetn] [get_bd_pins proc_sys_reset_a/ext_reset_in]
  connect_bd_net [get_bd_ports xresetn] [get_bd_pins proc_sys_reset_n/ext_reset_in]
  connect_bd_net [get_bd_ports xresetn] [get_bd_pins proc_sys_reset_u/ext_reset_in]
  connect_bd_net [get_bd_ports lckresetn] [get_bd_pins clk_wiz_0/locked]
  connect_bd_net [get_bd_ports sys_reset] [get_bd_pins clk_wiz_0/reset]
  
  connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_ports aclk]
  connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_pins axi_interconnect_0/aclk1]

  # Leaf SmartConnects live entirely in the aclk domain (clk_out1), reset by the
  # aclk-synchronous proc_sys_reset_a. Root MIs -> leaf SIs are already aclk, so
  # the xclk->aclk crossing happens once, in the root.
  if {$ctrl_cascade} {
    for {set k 0} {$k < $ctrl_n_leaf} {incr k} {
      connect_bd_net [get_bd_pins clk_wiz_0/clk_out1] [get_bd_pins axi_ic_leaf_$k/aclk]
      connect_bd_net [get_bd_pins proc_sys_reset_a/peripheral_aresetn] [get_bd_pins axi_ic_leaf_$k/aresetn]
    }
  }

########################################################################################################
# Create address segments
########################################################################################################
  
  create_bd_addr_seg -range 0x00008000 -offset 0x00000000 [get_bd_addr_spaces /axi_main] [get_bd_addr_segs axi_cnfg/Reg] SEG_axi_cnfg_Reg

  if {$cnfg(en_avx) eq 1} { 
    for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
      set cmd [format "create_bd_addr_seg -range 0x00040000 -offset 0x000%02x0000 \[get_bd_addr_spaces /axi_main] \[get_bd_addr_segs axi_ctrl_$i/Reg] SEG_axi_ctrl_$i\_Reg" [expr {0x10 + $i * 4}]]
      eval $cmd
      set cmd [format "create_bd_addr_seg -range 0x00040000 -offset 0x00%03x0000 \[get_bd_addr_spaces /axi_main] \[get_bd_addr_segs axim_ctrl_$i/Reg] SEG_axim_ctrl_$i\_Reg" [expr {0x100 + $i * 4}]]
      eval $cmd
    }
  } else {
    for {set i 0}  {$i < $cnfg(n_reg)} {incr i} {
      set cmd [format "create_bd_addr_seg -range 0x00040000 -offset 0x000%02x0000 \[get_bd_addr_spaces /axi_main] \[get_bd_addr_segs axi_ctrl_$i/Reg] SEG_axi_ctrl_$i\_Reg" [expr {0x10 + $i * 4}]]
      eval $cmd
    }
  }

  # Request window: 4 KB at axi_main + 0x0200_0000 (REQUEST_WINDOW_OFFS in driver/include/coyote_defs.h).
  if {$r5_window_route} {
    create_bd_addr_seg -range 0x00001000 -offset 0x02000000 [get_bd_addr_spaces /axi_main] [get_bd_addr_segs axi_r5_window/Reg] SEG_axi_r5_window_Reg
  }

  if {$cnfg(en_pr) eq 0} {
    assign_bd_address -offset 0x020240000000 -range 2M -target_address_space [get_bd_addr_spaces axi_debug_hub] [get_bd_addr_segs axi_dbg_hub_0/S_AXI_DBG_HUB/Mem0] -force
  }
  
  validate_bd_design

  save_bd_design
  close_bd_design $design_name 

  return 0
}
# End of cr_bd_design_ctrl()
