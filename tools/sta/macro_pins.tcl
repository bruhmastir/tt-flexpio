# Post-route timing at the SRAM macro pins, run on the GDS job's final netlist, SDC and SPEF
# (.github/workflows/gds.yaml, step "SRAM pin timing"),
# one corner per call: STA_CORNER = fast, typ, slow or fast_sramtyp. Same libraries, SDC (0.25 ns clock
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
array set std  {fast fast_1p32V_m40C typ typ_1p20V_25C slow slow_1p08V_125C fast_sramtyp fast_1p32V_m40C}
array set sram {fast fast_1p32V_m55C typ typ_1p20V_25C slow slow_1p08V_125C fast_sramtyp typ_1p20V_25C}
set c $::env(STA_CORNER)

read_liberty $lib/sg13cmos5l_stdcell/lib/sg13cmos5l_stdcell_$std($c).lib
foreach m $srams { read_liberty $lib/sg13cmos5l_sram/lib/${m}_$sram($c).lib }
read_db  $fin/odb/$top.odb
read_sdc $fin/sdc/$top.sdc
# The final SDC is written from the place-and-route constraints (src/pnr.sdc), which scale the SRAM
# hold checks by 1.8 so that hold repair covers this file's fast_sramtyp bound. Undo that here, so
# these reports use the sign-off constraints (src/signoff.sdc). A no-op if the scale is absent.
set_timing_derate -cell_check -early 1.0 [get_cells *u_sram]
read_spef [lindex [glob $fin/spef/nom/*.spef $fin/spef/*.spef] 0]

set cells [get_cells *u_sram]
set ins   [get_pins -of_objects $cells -filter "direction == input"]
set outs  [get_pins -of_objects $cells -filter "direction == output"]
puts "######## corner $c (std cells $std($c), SRAM $sram($c))"
puts "SRAM instances: [llength $cells], input pins: [llength $ins], output pins: [llength $outs]"
puts "design worst hold / setup slack:"
report_worst_slack -min -digits 3
report_worst_slack -max -digits 3
puts "hold into SRAM input pins (worst 10 endpoints):"
report_checks -path_delay min -to $ins -group_path_count 10 -endpoint_path_count 1 -format end -digits 3
if {$c ne "fast_sramtyp"} {
    puts "hold from SRAM outputs (worst 5):"
    report_checks -path_delay min -through $outs -group_path_count 5 -endpoint_path_count 1 -format end -digits 3
    puts "setup into SRAM input pins (worst 5):"
    report_checks -path_delay max -to $ins -group_path_count 5 -endpoint_path_count 1 -format end -digits 3
}
if {$c eq "fast"} {
    puts "\nWorst hold path into an SRAM pin, in full:"
    report_checks -path_delay min -to $ins -fields {slew cap} -digits 3
}
