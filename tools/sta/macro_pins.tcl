# Post-route timing at the SRAM macro pins, run on the GDS job's final netlist, SDC and SPEF
# (.github/workflows/gds.yaml, step "SRAM pin timing"). Same libraries, SDC (0.25 ns clock
# uncertainty, +/-5 % derate) and extracted parasitics as LibreLane's STAPostPNR step.
#
# The PDK has the SRAM's fast library only at -55 C, and the flow uses it for the
# nom_fast_1p32V_m40C corner. The macro's hold requirement grows from the fast to the
# typical corner (0.34 -> 0.52 ns on the A port's address arc), so the -55 C file slightly
# understates it at -40 C. Corner "fast_sramtyp" bounds that: fast standard cells and wires
# with the SRAM's typical library, whose hold requirements are all larger. If hold into the
# SRAM pins holds there, it holds at -40 C. (Paths launched by the SRAM are not bounded by
# this corner: its typical clock-to-output is slower.)
set lib  /home/runner/pdk/ihp-sg13cmos5l/libs.ref
set top  tt_um_bruhmastir_flexpio
set fin  runs/wokwi/final
set srams {RM_IHPSG13_2P_512x32_c2_bm_bist RM_IHPSG13_2P_1024x16_c2_bm_bist}

define_corners fast typ slow fast_sramtyp
foreach {c std sram} {
    fast         fast_1p32V_m40C fast_1p32V_m55C
    typ          typ_1p20V_25C   typ_1p20V_25C
    slow         slow_1p08V_125C slow_1p08V_125C
    fast_sramtyp fast_1p32V_m40C typ_1p20V_25C
} {
    read_liberty -corner $c $lib/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_$std.lib
    foreach m $srams { read_liberty -corner $c $lib/sg13cmos5l_sram/lib/${m}_$sram.lib }
}
read_verilog $fin/nl/$top.nl.v
link_design $top
read_sdc $fin/sdc/$top.sdc
set spef [lindex [glob $fin/spef/nom/*.spef $fin/spef/*.spef] 0]
foreach c {fast typ slow fast_sramtyp} { read_spef -corner $c $spef }

set cells [get_cells *u_sram]
set ins   [get_pins -of_objects $cells -filter "direction == input"]
set outs  [get_pins -of_objects $cells -filter "direction == output"]
puts "SRAM instances: [llength $cells], input pins: [llength $ins], output pins: [llength $outs]"

foreach c {fast typ slow fast_sramtyp} {
    puts "\n######## corner $c"
    puts "design worst hold / setup slack:"
    report_worst_slack -min -corner $c -digits 3
    report_worst_slack -max -corner $c -digits 3
    puts "hold into SRAM input pins (worst 10 endpoints):"
    report_checks -path_delay min -corner $c -to $ins -group_path_count 10 -endpoint_path_count 1 -format end -digits 3
    if {$c ne "fast_sramtyp"} {
        puts "hold from SRAM outputs (worst 5):"
        report_checks -path_delay min -corner $c -through $outs -group_path_count 5 -endpoint_path_count 1 -format end -digits 3
        puts "setup into SRAM input pins (worst 5):"
        report_checks -path_delay max -corner $c -to $ins -group_path_count 5 -endpoint_path_count 1 -format end -digits 3
    }
}
puts "\nWorst hold path into an SRAM pin at the fast corner, in full:"
report_checks -path_delay min -corner fast -to $ins -fields {slew cap} -digits 3
