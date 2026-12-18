set proj_dir "build_pynq_yolov8_int8"
file mkdir "$proj_dir/out"

set dcp [lindex [glob -nocomplain "$proj_dir/*.runs/impl_1/*_routed.dcp"] 0]
if {$dcp eq ""} {
    error "Could not find routed DCP under $proj_dir/*.runs/impl_1/"
}
puts "Opening routed checkpoint: $dcp"
open_checkpoint $dcp

set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
puts "INITIAL CHECKPOINT SLACK: WNS=$wns ns, WHS=$whs ns"

if {$wns < 0.0 || $whs < 0.0} {
    puts "Running post-route phys_opt_design + route_design..."
    phys_opt_design -directive AggressiveExplore
    route_design -directive Explore
    set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
    set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
    puts "POST-OPT SLACK: WNS=$wns ns, WHS=$whs ns"
}

if {$wns < 0.0 || $whs < 0.0} {
    puts "Running one extra optimization pass (-tns_cleanup)..."
    phys_opt_design -directive AggressiveExplore
    route_design -tns_cleanup
    set wns [get_property SLACK [lindex [get_timing_paths -max_paths 1 -setup] 0]]
    set whs [get_property SLACK [lindex [get_timing_paths -max_paths 1 -hold] 0]]
    puts "FINAL LIVE SLACK: WNS=$wns ns, WHS=$whs ns"
}

report_timing_summary -file "$proj_dir/out/timing_summary.rpt"
report_utilization -file "$proj_dir/out/utilization.rpt"

if {$wns < 0.0 || $whs < 0.0} {
    error "TIMING FAILED (WNS=$wns ns, WHS=$whs ns). Bitstream generation aborted!"
}

write_checkpoint -force "$proj_dir/out/routed_100mhz_closed.dcp"
write_bitstream -force "$proj_dir/out/pynq_yolov8_int8.bit"

set hwh [lindex [glob -nocomplain \
    "$proj_dir/*.gen/sources_1/bd/design_1/hw_handoff/design_1.hwh" \
    "$proj_dir/*.srcs/sources_1/bd/design_1/hw_handoff/design_1.hwh" \
    "$proj_dir/*.gen/sources_1/bd/*/hw_handoff/*.hwh" \
    "$proj_dir/*.srcs/sources_1/bd/*/hw_handoff/*.hwh"] 0]
if {$hwh eq ""} {
    error "Could not find .hwh handoff file under $proj_dir/"
}
file copy -force $hwh "$proj_dir/out/pynq_yolov8_int8.hwh"
puts "SUCCESS: Live timing closed (WNS=$wns ns, WHS=$whs ns) and exported pynq_yolov8_int8.bit + pynq_yolov8_int8.hwh"
