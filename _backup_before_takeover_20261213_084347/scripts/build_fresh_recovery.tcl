# Fresh recovery build for Basys 3 / Vivado 2026.1.
# This does NOT delete or alter the user's previous build/vivado directory.
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR   [file normalize [file join $SCRIPT_DIR ..]]
set BUILD_DIR  [file normalize [file join $ROOT_DIR build_uart_fix vivado]]
file mkdir $BUILD_DIR

# Only the dedicated recovery output directory is disposable.
if {[file exists $BUILD_DIR]} { file delete -force $BUILD_DIR }
file mkdir $BUILD_DIR
set_param general.maxThreads 2

set FPGA_PART xc7a35tcpg236-1
set PROJECT_NAME riscv_adas_soc_recovery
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
    "$ROOT_DIR/rtl/fpga/uart_rx_byte.sv" \
    "$ROOT_DIR/rtl/fpga/road_frame_parser.sv" \
    "$ROOT_DIR/rtl/fpga/road_image_ingress.sv" \
    "$ROOT_DIR/rtl/fpga/uart_adas_reporter.sv" \
]
foreach f $rtl_files {
    if {![file exists $f]} { error "Missing RTL source: $f" }
}
add_files $rtl_files
set mem_file "$ROOT_DIR/firmware/fpga_test_data.mem"
if {![file exists $mem_file]} { error "Missing RAM init file: $mem_file" }
add_files $mem_file
set_property file_type {Memory Initialization Files} [get_files $mem_file]
set_property generic "RAM_INIT_FILE=\"$mem_file\"" [current_fileset]
add_files -fileset constrs_1 "$ROOT_DIR/constraints/basys3.xdc"
set_property top soc_top_fpga [current_fileset]
update_compile_order -fileset sources_1

# Add end-to-end and ADAS unit regression tops.
add_files -fileset sim_1 [list \
    "$ROOT_DIR/sim/firmware_cnn_adas_tb.sv" \
    "$ROOT_DIR/sim/adas_feature_reducer_tb.sv" \
    "$ROOT_DIR/sim/adas_decision_tb.sv" \
    "$ROOT_DIR/sim/uart_rx_byte_tb.sv" \
    "$ROOT_DIR/sim/road_frame_parser_tb.sv" \
]
set_property top firmware_cnn_adas_tb [get_filesets sim_1]
update_compile_order -fileset sim_1

puts "RECOVERY: synthesis starting; existing build/vivado is untouched."
launch_runs synth_1 -jobs 2
wait_on_run synth_1
set synth_status [get_property STATUS [get_runs synth_1]]
puts "SYNTHESIS STATUS: $synth_status"
if {![string match "*Complete*" $synth_status]} { error "Synthesis failed: $synth_status" }
open_run synth_1
report_utilization -file "$BUILD_DIR/synthesis_utilization.rpt"
report_timing_summary -file "$BUILD_DIR/synthesis_timing.rpt"
report_clocks -file "$BUILD_DIR/synthesis_clocks.rpt"
write_checkpoint -force "$BUILD_DIR/synth_checkpoint.dcp"
close_design

puts "RECOVERY: implementation starting with direct 100 MHz clock and 2 worker threads."
launch_runs impl_1 -to_step write_bitstream -jobs 1
wait_on_run impl_1
set impl_status [get_property STATUS [get_runs impl_1]]
puts "IMPLEMENTATION STATUS: $impl_status"
if {![string match "*Complete*" $impl_status]} { error "Implementation failed: $impl_status" }
open_run impl_1
report_utilization -file "$BUILD_DIR/implementation_utilization.rpt"
report_timing_summary -delay_type min_max -file "$BUILD_DIR/post_route_timing.rpt"
report_timing -delay_type max -max_paths 20 -file "$BUILD_DIR/top20_setup_paths.rpt"
report_timing -delay_type min -max_paths 20 -file "$BUILD_DIR/top20_hold_paths.rpt"
report_clocks -file "$BUILD_DIR/post_route_clocks.rpt"
report_route_status -file "$BUILD_DIR/route_status.rpt"
report_drc -file "$BUILD_DIR/post_route_drc.rpt"
write_checkpoint -force "$BUILD_DIR/routed_checkpoint.dcp"

set setup_paths [get_timing_paths -delay_type max -max_paths 1]
if {[llength $setup_paths] == 0} { error "No setup path found; check clock constraints." }
set wns [get_property SLACK [lindex $setup_paths 0]]
set hold_paths [get_timing_paths -delay_type min -max_paths 1]
if {[llength $hold_paths] == 0} { error "No hold path found; check clock constraints." }
set whs [get_property SLACK [lindex $hold_paths 0]]
puts "POST-ROUTE WNS: $wns ns"
puts "POST-ROUTE WHS: $whs ns"

set bit_file "$BUILD_DIR/${PROJECT_NAME}.runs/impl_1/soc_top_fpga.bit"
if {![file exists $bit_file]} { error "Bitstream not found: $bit_file" }
if {$wns < 0.0 || $whs < 0.0} {
    puts "BITSTREAM GENERATED BUT TIMING SIGNOFF FAILED. DO NOT PROGRAM FOR A DEMONSTRATION."
    error "Timing signoff failed: WNS=$wns ns, WHS=$whs ns"
}
puts "TIMING SIGNOFF: PASS"
puts "BITSTREAM: $bit_file"
puts "RECOVERY BUILD COMPLETE"
close_design
close_project
exit 0
