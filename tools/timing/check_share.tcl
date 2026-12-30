# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (c) 2026 rtzor (Palimbit)
#
# Checks, on a fitted project with COMPACT_CPU = 2, the constraints that
# rtl/palim286.sdc makes with palim286_share 1. The table below is the time
# model of rtl/palim286_exec.sv and rtl/palim286_decode.sv (SHARE), written
# apart from the constraints: for each group of registers the last fabric
# clock in which it changes and the first one in which it is loaded,
# counted from the cpu_ce_i edge (0). A path may use the clocks from the
# change to the load, or to the load of the next processor clock when that
# one comes first. Every timed pair of registers must have a setup
# relationship no longer than that, and a hold relationship no longer than 0.
# The test load port must be tied off: it writes the registers in other
# clocks.
# Use: quartus_sta -t check_share.tcl <project> [<instance path> [<ratio>]]
# Exit code 0 when all checks pass.

set project [lindex $argv 0]
set cpu_path ""
set ratio 8
if {[llength $argv] > 1} { set cpu_path [lindex $argv 1] }
if {[llength $argv] > 2} { set ratio [lindex $argv 2] }
project_open $project
create_timing_netlist
read_sdc
update_timing_netlist
set iu "${cpu_path}palim286_decode:u_iu|"
set eu "${cpu_path}palim286_exec:u_eu|"

# name, last change, first load, patterns
set model [list \
  phase  {}  {}  [list "${eu}sh_ph*" "${iu}ce_d*"] \
  ring   0  $ratio   [list "${iu}rp*"] \
  hq     1  $ratio   [list "${iu}*qram*"] \
  srom   1  1    [list "${eu}palim286_sromd:*|*"] \
  drom   2  2    [list "${eu}palim286_dromd:*|*"] \
  seg    3  3    [list "${eu}palim286_segram:*|*"] \
  gram   6  6    [list "${eu}palim286_gpram:*|*"] \
  gpr    4  $ratio   [list "${eu}R\[*"] \
  p1v    3  3    [list "${eu}p1_v*"] \
  p1sel  0  $ratio  [list "${eu}p1_en*" "${eu}p1_i*" "${eu}p1_m*"] \
  p1go   3  3    [list "${eu}p1_go*"] \
  laon   3  $ratio   [list "${eu}la_on*"] \
  csc    2  $ratio   [list "${eu}cs_b*" "${eu}cs_l*"] \
  esds   3  $ratio   [list "${eu}es_a*" "${eu}ds_a*"] \
  mul    0  $ratio  [list "${eu}mu_a*" "${eu}mu_b*"] \
  segwr  {}  $ratio  [list "${eu}sr_*" "${eu}gr_*" "${eu}nes_p*" "${eu}nds_p*"] \
  div    {}  2   [list "${eu}dv_*" "${eu}dvs_*"] \
]
# pairs the table does not give: the divider makes a step every two clocks
# and its results are used in a later processor clock (a remainder in clock
# 3 of the one after the signs, made in clocks 4 and 6); a value written in
# clock 4 of the register file (p1sel says where; any other register reaches
# the file with cpu_ce_i), or a write registered for a block RAM; the
# read address of the decoded queue; the high half of a product, used in
# clock 3 of the processor clock after the one that follows the operands
set special [dict create mul,p1v $ratio ring,hq 1 div,div 2 div,ce $ratio div,gpr $ratio div,p1v [expr {$ratio - 3}] div,* $ratio \
  p1v,gpr 1 p1go,gpr 1 p1v,segwr 1 p1go,segwr 1 p1sel,gpr 4 p1sel,segwr 4 segwr,* 1 phase,* 1]

set fail 0
set names {}
set group [dict create]; set bits [dict create]
set known [dict create]
foreach {name l c pats} $model {
  set col [get_registers -nowarn [lindex $pats 0]]
  foreach p [lrange $pats 1 end] { set col [add_to_collection $col [get_registers -nowarn $p]] }
  set G($name) $col; set L($name) $l; set C($name) $c
  lappend names $name
  set k [get_collection_size $col]
  puts "group $name: $k registers"
  if {$k == 0} { puts "FAIL: group $name is empty"; set fail 1 }
  foreach_in_collection r $col { dict set known [get_register_info -name $r] 1 }
}
# every other register of the units changes and loads with cpu_ce_i
set rest {}
foreach u {palim286_bus:u_bus palim286_decode:u_iu palim286_exec:u_eu} {
  foreach_in_collection r [get_registers -nowarn "${cpu_path}${u}|*"] {
    set nm [get_register_info -name $r]
    if {![dict exists $known $nm]} { lappend rest $nm }
  }
}
set G(ce) [get_registers $rest]; set L(ce) 0; set C(ce) $ratio
lappend names ce
puts "group ce: [llength $rest] registers"

set clk [get_clocks *]
set period [get_clock_info -period [lindex [query_collection $clk] 0]]
proc allowed {f t} {
  global special L C ratio
  foreach key [list "$f,$t" "$f,*"] { if {[dict exists $special $key]} { return [dict get $special $key] } }
  set d [expr {$C($t) - $L($f)}]
  if {$d <= 0} { incr d $ratio }
  return $d
}
# the group of a register, and the registers of a group by name without the
# bit index
foreach g $names {
  foreach_in_collection r $G($g) {
    set nm [get_register_info -name $r]
    dict set group $nm $g
    regsub -all {\[[0-9]+\]|~.*$} $nm {} base
    regsub {(ram_block[0-9]+a)[0-9]+} $base {\1} base
    dict lappend bits "$g $base" $nm
  }
}
# The constraints select registers by name, so all the bits of one name have
# the same relationship to an endpoint: the worst path from each name to
# each endpoint shows every one of them. The worst path of an endpoint alone
# would hide a longer relationship behind a shorter one.
dict for {key regs} $bits {
  set f [lindex $key 0]
  foreach_in_collection p [get_timing_paths -setup -npaths 100000 -nworst 1 -from [get_registers $regs] -to [all_registers]] {
    set to [get_node_info -name [get_path_info -to $p]]
    if {![dict exists $group $to]} continue
    set t [dict get $group $to]
    set rel [expr {[get_path_info -clock_relationship $p] / $period}]
    set sl [get_path_info -slack $p]
    if {![info exists K($f,$t)]} { set K($f,$t) 0; set top($f,$t) 0; set slack($f,$t) 1e9 }
    incr K($f,$t)
    if {$sl < $slack($f,$t)} { set slack($f,$t) $sl }
    if {$rel > $top($f,$t)} { set top($f,$t) $rel; set worst($f,$t) "[get_node_info -name [get_path_info -from $p]] -> $to" }
  }
}
foreach f $names {
  foreach t $names {
    if {![info exists K($f,$t)]} continue
    if {$t eq "phase"} { set want [expr {$f eq "phase" ? 1 : $ratio}] } else { set want [allowed $f $t] }
    set bad [expr {$top($f,$t) > $want + 0.01}]
    puts [format "%s %-6s to %-6s %6d paths, constrained to %.0f clocks, %d available, slack %.3f" \
      [expr {$bad ? "FAIL:" : "ok   "}] $f $t $K($f,$t) $top($f,$t) $want $slack($f,$t)]
    if {$bad} { set fail 1; puts "      $worst($f,$t)" }
  }
}
set k 0
foreach_in_collection p [get_timing_paths -hold -npaths 20000] {
  incr k
  if {[get_path_info -clock_relationship $p] > 0.001} {
    puts "FAIL: hold relationship [get_path_info -clock_relationship $p] [get_node_info -name [get_path_info -from $p]] -> [get_node_info -name [get_path_info -to $p]]"; set fail 1
  }
}
puts "hold: the $k worst paths checked, expected relationship 0"
project_close
if {$fail} { puts "RESULT: FAIL"; exit 1 } else { puts "RESULT: PASS"; exit 0 }
