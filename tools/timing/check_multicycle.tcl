# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
#
# Checks, on a fitted project, that the multicycle constraints of
# rtl/palim286.sdc cover exactly the processor registers:
#   1. under the pcs286_palim286 instance, the only registers left out are
#      the cpu_ce_i spacing check (ce_gap, timing_overrun_o);
#   2. every timed path between processor registers has a setup
#      relationship of palim286_ce_ratio fabric periods and a hold
#      relationship of 0 (hold palim286_ce_ratio - 1);
#   3. paths that start or end outside the processor keep one period.
# This covers COMPACT_CPU 0 and 1; COMPACT_CPU = 2 has paths of 1 to 8 fabric
# clocks (palim286_share in rtl/palim286.sdc): check_share.tcl checks it.
# Use: quartus_sta -t check_multicycle.tcl <project> [<instance path> [<ratio>]]
# Exit code 0 when all checks pass.

set project [lindex $argv 0]
set palim286_path ""
set palim286_ce_ratio 4
if {[llength $argv] > 1} { set palim286_path [lindex $argv 1] }
if {[llength $argv] > 2} { set palim286_ce_ratio [lindex $argv 2] }
project_open $project
create_timing_netlist
read_sdc
update_timing_netlist

set fail 0
set ratio $palim286_ce_ratio
# the same set as rtl/palim286.sdc
set cpu [get_registers -nowarn "${palim286_path}palim286_bus:u_bus|*"]
foreach u {palim286_decode:u_iu palim286_exec:u_eu} {
  set cpu [add_to_collection $cpu [get_registers -nowarn "${palim286_path}${u}|*"]]
}
set cpu [add_to_collection $cpu [get_registers -nowarn "${palim286_path}retired_count_o*"]]
set cpu [add_to_collection $cpu [get_registers -nowarn "${palim286_path}ia_*"]]
set cpu_names [dict create]
foreach_in_collection r $cpu { dict set cpu_names [get_register_info -name $r] 1 }
puts "processor registers: [dict size $cpu_names]"

# 1. registers of the instance outside the multicycle set
set allowed {^(ce_gap\[[0-9]+\]|timing_overrun_o(~reg0)?)$}
foreach_in_collection r [get_registers -nowarn "${palim286_path}*"] {
  set n [get_register_info -name $r]
  if {[dict exists $cpu_names $n]} continue
  set local [string range $n [string length $palim286_path] end]
  if {[string first "|" $local] < 0 && [regexp $allowed $local]} {
    puts "single-cycle register: $n"
  } else {
    puts "FAIL: register outside the multicycle set: $n"; set fail 1
  }
}

# 2 and 3. relationships of the timed paths
set clk [get_clocks *]
set period [get_clock_info -period [lindex [query_collection $clk] 0]]
proc check_paths {paths want label} {
  global fail
  set n 0
  foreach_in_collection p $paths {
    incr n
    set rel [get_path_info -clock_relationship $p]
    if {abs($rel - $want) > 0.001} {
      puts "FAIL: $label path [get_node_info -name [get_path_info -from $p]] -> [get_node_info -name [get_path_info -to $p]] relationship $rel, expected $want"
      set fail 1
    }
  }
  puts "$label: $n paths checked, expected relationship $want"
}
check_paths [get_timing_paths -setup -npaths 5000 -from $cpu -to $cpu] [expr {$ratio * $period}] "setup, processor to processor"
check_paths [get_timing_paths -hold -npaths 5000 -from $cpu -to $cpu] 0.0 "hold, processor to processor"
check_paths [get_timing_paths -setup -npaths 5000 -from [get_ports *] -to $cpu] $period "setup, ports to processor"
check_paths [get_timing_paths -setup -npaths 5000 -from $cpu -to [get_ports *]] $period "setup, processor to ports"
foreach_in_collection p [get_timing_paths -setup -npaths 1 -from $cpu -to $cpu] {
  puts "worst processor-to-processor setup slack: [get_path_info -slack $p] ns at $ratio x $period ns"
}

project_close
if {$fail} { puts "RESULT: FAIL"; exit 1 } else { puts "RESULT: PASS"; exit 0 }
