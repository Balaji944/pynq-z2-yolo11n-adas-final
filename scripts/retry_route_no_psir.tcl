# Fallback route attempt: reload the fresh physical-optimization checkpoint
# and skip the router's optional physical-synthesis stage.
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR [file normalize [file join $SCRIPT_DIR ..]]
set RUN_DIR [file join $ROOT_DIR build_fresh vivado riscv_adas_soc_recovery.runs impl_1]
set PHYSOPT_DCP [file join $RUN_DIR soc_top_fpga_physopt.dcp]
set OUT_DIR [file join $ROOT_DIR build_fresh no_psir_retry]
file mkdir $OUT_DIR
set_param general.maxThreads 2

if {![file exists $PHYSOPT_DCP]} {
    error "No physical-optimization checkpoint found: $PHYSOPT_DCP"
}
puts "Fallback route: $PHYSOPT_DCP"
open_checkpoint $PHYSOPT_DCP
route_design -no_psir -timing_summary
report_route_status -file [file join $OUT_DIR route_status.rpt]
report_timing_summary -delay_type min_max -file [file join $OUT_DIR timing.rpt]
report_drc -file [file join $OUT_DIR drc.rpt]
write_checkpoint -force [file join $OUT_DIR routed_no_psir.dcp]

set setup_paths [get_timing_paths -delay_type max -max_paths 1]
set hold_paths [get_timing_paths -delay_type min -max_paths 1]
if {[llength $setup_paths] == 0 || [llength $hold_paths] == 0} {
    error "Fallback route completed but timing paths could not be evaluated."
}
set wns [get_property SLACK [lindex $setup_paths 0]]
set whs [get_property SLACK [lindex $hold_paths 0]]
puts "FALLBACK POST-ROUTE WNS: $wns ns"
puts "FALLBACK POST-ROUTE WHS: $whs ns"
if {$wns < 0.0 || $whs < 0.0} {
    puts "Fallback route is not timing-clean; bitstream will NOT be generated."
    error "Fallback timing signoff failed."
}
set BITFILE [file join $OUT_DIR soc_top_fpga.bit]
write_bitstream -force $BITFILE
puts "FALLBACK TIMING SIGNOFF: PASS"
puts "FALLBACK BITSTREAM: $BITFILE"
close_design
exit 0
