# RISC-V CNN ADAS SoC - clean Vivado build
# Run from Vivado Tcl Console:
#   cd <clean-project-folder>
#   source scripts/build_fpga.tcl
#
# Fixed target: Basys 3 xc7a35tcpg236-1. Change the part only together with
# a verified pin-constraint file for the replacement board.
# The board clock is 100 MHz; the top-level MMCM generates
# the 50 MHz SoC/UART clock. XDC maps every package pin and excludes only the
# asynchronous button/indicator/UART interfaces from synchronous timing analysis.

set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR   [file normalize "$SCRIPT_DIR/.."]
set BUILD_DIR  [file normalize "$ROOT_DIR/build/vivado"]
# Close any currently open Vivado project before replacing its build directory.
if {[llength [get_projects -quiet]] > 0} {
    close_project
}
# Always build from an empty generated-output directory so stale run data
# cannot be mistaken for a successful result from this source revision.
file delete -force $BUILD_DIR
file mkdir $BUILD_DIR

set FPGA_PART xc7a35tcpg236-1
set PROJECT_NAME riscv_adas_soc_clean

create_project $PROJECT_NAME $BUILD_DIR -part $FPGA_PART -force

set rtl_files [list \
    "$ROOT_DIR/rtl/soc_top.sv" \
    "$ROOT_DIR/rtl/soc_top_fpga.sv" \
    "$ROOT_DIR/firmware/firmware_rom.sv" \
    "$ROOT_DIR/rtl/core/rv32i_core.sv" \
    "$ROOT_DIR/rtl/bus/simple_bus_interconnect.sv" \
    "$ROOT_DIR/rtl/bus/memory_arbiter.sv" \
    "$ROOT_DIR/rtl/memory/soc_ram.sv" \
    "$ROOT_DIR/rtl/accel/cnn_accel_regs.sv" \
    "$ROOT_DIR/rtl/accel/cnn_accel_wrapper.sv" \
    "$ROOT_DIR/rtl/accel/cnn_memory_stream.sv" \
    "$ROOT_DIR/rtl/accel/cnn_layer1_dsp_pipelined.sv" \
    "$ROOT_DIR/rtl/accel/cnn_conv3x3_16mac_stream_dsp.sv" \
    "$ROOT_DIR/rtl/accel/sliding_window_3x3.sv" \
    "$ROOT_DIR/rtl/accel/feature_vector_fifo.sv" \
    "$ROOT_DIR/rtl/accel/relu_quantize.sv" \
    "$ROOT_DIR/rtl/accel/maxpool2x2_vector16_pipe.sv" \
    "$ROOT_DIR/rtl/accel/cnn_output_writer.sv" \
    "$ROOT_DIR/rtl/adas/adas_feature_reducer.sv" \
    "$ROOT_DIR/rtl/adas/adas_decision.sv" \
    "$ROOT_DIR/rtl/dma/dma_regs.sv" \
    "$ROOT_DIR/rtl/dma/simple_dma.sv" \
    "$ROOT_DIR/rtl/fpga/sevenseg_4digit.sv" \
    "$ROOT_DIR/rtl/fpga/uart_tx_byte.sv" \
    "$ROOT_DIR/rtl/fpga/uart_adas_reporter.sv" \
]
add_files $rtl_files
set mem_file "$ROOT_DIR/firmware/fpga_test_data.mem"
add_files $mem_file
set_property file_type {Memory Initialization Files} [get_files $mem_file]
set_property generic "RAM_INIT_FILE=\"$mem_file\"" [current_fileset]
add_files -fileset constrs_1 "$ROOT_DIR/constraints/basys3.xdc"
set_property top soc_top_fpga [current_fileset]
update_compile_order -fileset sources_1

# Behavioral regression tops; firmware_cnn_adas_tb is the default top.
add_files -fileset sim_1 [list \
    "$ROOT_DIR/sim/firmware_cnn_adas_tb.sv" \
    "$ROOT_DIR/sim/adas_feature_reducer_tb.sv" \
    "$ROOT_DIR/sim/adas_decision_tb.sv" \
]
set_property top firmware_cnn_adas_tb [get_filesets sim_1]
update_compile_order -fileset sim_1


# Synthesis
launch_runs synth_1 -jobs 4
wait_on_run synth_1
set synth_status [get_property STATUS [get_runs synth_1]]
puts "SYNTHESIS STATUS: $synth_status"
if {![string match "*Complete*" $synth_status]} {
    error "Synthesis did not complete successfully: $synth_status"
}
open_run synth_1
report_utilization -file "$BUILD_DIR/synthesis_utilization.rpt"
report_timing_summary -file "$BUILD_DIR/synthesis_timing.rpt"
report_clocks -file "$BUILD_DIR/synthesis_clocks.rpt"
write_checkpoint -force "$BUILD_DIR/synth_checkpoint.dcp"
close_design

# Implementation through routing
launch_runs impl_1 -to_step write_bitstream -jobs 4
wait_on_run impl_1
set impl_status [get_property STATUS [get_runs impl_1]]
puts "IMPLEMENTATION STATUS: $impl_status"
if {![string match "*route_design Complete*" $impl_status] && ![string match "*Complete*" $impl_status]} {
    error "Implementation/route did not complete: $impl_status"
}
open_run impl_1
report_utilization -file "$BUILD_DIR/implementation_utilization.rpt"
report_timing_summary -delay_type min_max -file "$BUILD_DIR/post_route_timing.rpt"
report_timing -delay_type max -max_paths 20 -file "$BUILD_DIR/top20_setup_paths.rpt"
report_timing -delay_type min -max_paths 20 -file "$BUILD_DIR/top20_hold_paths.rpt"
report_clocks -file "$BUILD_DIR/post_route_clocks.rpt"
report_clock_utilization -file "$BUILD_DIR/clock_utilization.rpt"
report_methodology -file "$BUILD_DIR/post_route_methodology.rpt"
check_timing -verbose -file "$BUILD_DIR/post_route_check_timing.rpt"
report_route_status -file "$BUILD_DIR/route_status.rpt"
report_drc -file "$BUILD_DIR/post_route_drc.rpt"
write_checkpoint -force "$BUILD_DIR/routed_checkpoint.dcp"

set worst_path [get_timing_paths -delay_type max -max_paths 1]
if {[llength $worst_path] == 0} {
    error "No setup timing path was returned; inspect clock propagation and constraints."
}
set wns [get_property SLACK [lindex $worst_path 0]]
puts "POST-ROUTE WORST SETUP SLACK: $wns ns"
if {$wns < 0.0} {
    error "Post-route setup timing failed: WNS=$wns ns. See post_route_timing.rpt and top20_setup_paths.rpt."
}

set worst_hold_path [get_timing_paths -delay_type min -max_paths 1]
if {[llength $worst_hold_path] == 0} {
    error "No hold timing path was returned; inspect clock propagation and constraints."
}
set whs [get_property SLACK [lindex $worst_hold_path 0]]
puts "POST-ROUTE WORST HOLD SLACK: $whs ns"
if {$whs < 0.0} {
    error "Post-route hold timing failed: WHS=$whs ns. See post_route_timing.rpt and top20_hold_paths.rpt."
}

set bit_file "$BUILD_DIR/${PROJECT_NAME}.runs/impl_1/soc_top_fpga.bit"
if {![file exists $bit_file]} {
    error "Implementation reported completion but bitstream is missing: $bit_file"
}
puts "BITSTREAM: $bit_file"
puts "Reports and checkpoints are in: $BUILD_DIR"
close_design
puts "Project remains open. Run the firmware/ADAS simulation with: launch_simulation -simset sim_1 -mode behavioral; run all"
