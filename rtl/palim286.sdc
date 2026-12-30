# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
#
# Timing constraints of the palim286 processor (pcs286_palim286).
#
# Every processor register updates only on a cpu_ce_i pulse, and the pulses
# come at most once every CE_RATIO fabric clocks. A path from one processor
# register to another therefore has CE_RATIO fabric clocks: setup CE_RATIO,
# hold CE_RATIO - 1. Paths from or to the board (ports, and the ce_gap
# counter that checks the pulse spacing) keep one fabric clock.
#
# Before reading this file the project may set:
#   palim286_ce_ratio  fabric clocks per processor clock (default 4); must
#                      equal the CE_RATIO parameter of pcs286_palim286
#   palim286_share     1 for COMPACT_CPU = 2 (default 0): the storage reached at
#                      different fabric clocks of a processor clock; needs a
#                      ratio of 8 or more (tools/timing/check_share.tcl)
#   palim286_path      hierarchy path of the pcs286_palim286 instance,
#                      ending in "|" (default: the top level)

if {![info exists palim286_ce_ratio]} { set palim286_ce_ratio 4 }
if {![info exists palim286_path]} { set palim286_path "" }

# the processor registers: the three units, the retired counter and the
# interrupt acknowledge sequencer (ia_*)
set palim286_regs [get_registers -nowarn "${palim286_path}palim286_bus:u_bus|*"]
foreach palim286_unit {palim286_decode:u_iu palim286_exec:u_eu} {
  set palim286_regs [add_to_collection $palim286_regs [get_registers -nowarn "${palim286_path}${palim286_unit}|*"]]
}
set palim286_regs [add_to_collection $palim286_regs [get_registers -nowarn "${palim286_path}retired_count_o*"]]
set palim286_regs [add_to_collection $palim286_regs [get_registers -nowarn "${palim286_path}ia_*"]]

set_multicycle_path -setup -from $palim286_regs -to $palim286_regs $palim286_ce_ratio
set_multicycle_path -hold  -from $palim286_regs -to $palim286_regs [expr {$palim286_ce_ratio - 1}]

# COMPACT_CPU = 2. Fabric clocks from the cpu_ce_i edge (0) at which each
# group is written and read (rtl/palim286_exec.sv, SHARE):
#   1  segment entries written; decoded queue and script ROM read
#   2  dispatch ROM read; divider loaded, then a step every two clocks
#   3  segment entries read; value of the second register write
#   4  second register write; 6 general register of the write data read
# Later statements take the place of earlier ones for the paths they share.
if {![info exists palim286_share]} { set palim286_share 0 }
if {$palim286_share} {
  set palim286_n $palim286_ce_ratio
  proc palim286_mc {from to cycles} {
    set_multicycle_path -setup -from $from -to $to $cycles
    set_multicycle_path -hold  -from $from -to $to [expr {$cycles - 1}]
  }
  proc palim286_get {args} {
    set c [get_registers -nowarn [lindex $args 0]]
    foreach x [lrange $args 1 end] { set c [add_to_collection $c [get_registers -nowarn $x]] }
    return $c
  }
  set palim286_eu "${palim286_path}palim286_exec:u_eu|"
  set palim286_iu "${palim286_path}palim286_decode:u_iu|"
  set palim286_all  $palim286_regs
  set palim286_gpr  [palim286_get "${palim286_eu}R\[*"]
  set palim286_qram [palim286_get "${palim286_iu}*qram*"]
  set palim286_drom [palim286_get "${palim286_eu}palim286_dromd:*|*"]
  set palim286_srom [palim286_get "${palim286_eu}palim286_sromd:*|*"]
  set palim286_sega [palim286_get "${palim286_eu}palim286_segram:*u_a|*"]
  set palim286_segx [palim286_get "${palim286_eu}palim286_segram:*u_x|*"]
  # written after the cpu_ce_i edge, used at the next one
  palim286_mc $palim286_gpr $palim286_all [expr {$palim286_n - 4}]
  palim286_mc [palim286_get "${palim286_eu}la_on*"] $palim286_all [expr {$palim286_n - 3}]
  palim286_mc [palim286_get "${palim286_eu}cs_b*" "${palim286_eu}cs_l*"] $palim286_all [expr {$palim286_n - 2}]
  palim286_mc [palim286_get "${palim286_eu}es_a*" "${palim286_eu}ds_a*"] $palim286_all [expr {$palim286_n - 3}]
  palim286_mc $palim286_qram $palim286_all [expr {$palim286_n - 1}]
  palim286_mc $palim286_srom $palim286_all [expr {$palim286_n - 1}]
  palim286_mc $palim286_drom $palim286_all [expr {$palim286_n - 2}]
  palim286_mc $palim286_sega $palim286_all [expr {$palim286_n - 3}]
  palim286_mc $palim286_segx $palim286_all [expr {$palim286_n - 3}]
  # read addresses
  palim286_mc $palim286_all $palim286_srom 1
  palim286_mc $palim286_all $palim286_drom 2
  palim286_mc $palim286_qram $palim286_drom 1
  foreach palim286_g [list $palim286_sega $palim286_segx] {
    palim286_mc $palim286_all $palim286_g 3
    palim286_mc $palim286_qram $palim286_g 2
    palim286_mc $palim286_srom $palim286_g 2
    palim286_mc $palim286_drom $palim286_g 1
  }
  # the general registers for the write data, read in clock 6
  set palim286_gram [palim286_get "${palim286_eu}palim286_gpram:*|*"]
  palim286_mc $palim286_all $palim286_gram 6
  palim286_mc $palim286_srom $palim286_gram 5
  palim286_mc $palim286_qram $palim286_gram 5
  palim286_mc $palim286_drom $palim286_gram 4
  foreach palim286_g [list $palim286_sega $palim286_segx] { palim286_mc $palim286_g $palim286_gram 3 }
  palim286_mc $palim286_gram $palim286_all [expr {$palim286_n - 6}]
  # the divider: a step every two fabric clocks; its results are used in a
  # later processor clock
  set palim286_dv [palim286_get "${palim286_eu}dv_*" "${palim286_eu}dvs_*"]
  if {[get_collection_size $palim286_dv] > 0} {
    palim286_mc $palim286_all $palim286_dv 2
  }
  # the second register write
  palim286_mc $palim286_all [palim286_get "${palim286_eu}p1_v*"] 3
  palim286_mc $palim286_srom [palim286_get "${palim286_eu}p1_v*"] 2
  palim286_mc $palim286_qram [palim286_get "${palim286_eu}p1_v*"] 2
  palim286_mc $palim286_drom [palim286_get "${palim286_eu}p1_v*"] 1
  foreach palim286_g [list $palim286_sega $palim286_segx] { palim286_mc $palim286_g [palim286_get "${palim286_eu}p1_v*"] [expr {$palim286_n - 3}] }
  palim286_mc $palim286_dv [palim286_get "${palim286_eu}p1_v*"] [expr {$palim286_n - 3}]
  palim286_mc [palim286_get "${palim286_eu}mu_*"] [palim286_get "${palim286_eu}p1_v*"] $palim286_n
  palim286_mc [palim286_get "${palim286_eu}p1_en*" "${palim286_eu}p1_i*" "${palim286_eu}p1_m*"] $palim286_all 3
  # one fabric clock
  palim286_mc [palim286_get "${palim286_iu}rp*" "${palim286_iu}ce_d*" "${palim286_eu}sh_ph*" "${palim286_eu}p1_go*" "${palim286_eu}p1_v*" "${palim286_eu}sr_*" "${palim286_eu}gr_*" "${palim286_eu}nes_p*" "${palim286_eu}nds_p*" "${palim286_eu}tl_*"] $palim286_all 1
}
