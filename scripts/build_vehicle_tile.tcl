# Non-destructive Basys 3 build for the native-resolution tile detector.
# Run in Vivado Tcl: cd <project-root>; source scripts/build_vehicle_tile.tcl
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR [file normalize [file join $SCRIPT_DIR ..]]
set BUILD_DIR [file normalize [file join $ROOT_DIR build_vehicle_tile vivado]]
set FPGA_PART xc7a35tcpg236-1
set PROJECT_NAME vehicle_tile_basys3
set WEIGHT_DIR [file join $ROOT_DIR runs vehicle_tile int8]

if {[file exists $BUILD_DIR]} {
    error "Tile build directory already exists; choose a fresh output folder to preserve prior results: $BUILD_DIR"
}
foreach name {conv1_weights.hex conv1_bias.hex conv1_requant.hex conv2_weights.hex conv2_bias.hex conv2_requant.hex conv3_weights.hex conv3_bias.hex conv3_requant.hex conv4_weights.hex conv4_bias.hex conv4_requant.hex conv5_weights.hex conv5_bias.hex conv5_requant.hex head_weights.hex head_bias.hex head_requant.hex sigmoid_lut.hex} {
    set path [file join $WEIGHT_DIR $name]
    if {![file exists $path]} { error "Missing trained/exported tile weights: $path" }
}

set rtl_files [list \
    "$ROOT_DIR/rtl/soc_top.sv" \
    "$ROOT_DIR/rtl/soc_top_fpga_vehicle_tile.sv" \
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
    "$ROOT_DIR/rtl/accel/vehicle_tile_detector_core.sv" \
    "$ROOT_DIR/rtl/adas/adas_feature_reducer.sv" \
    "$ROOT_DIR/rtl/adas/adas_decision.sv" \
    "$ROOT_DIR/rtl/adas/vehicle_tile_box_decoder.sv" \
    "$ROOT_DIR/rtl/dma/dma_regs.sv" \
    "$ROOT_DIR/rtl/dma/simple_dma.sv" \
    "$ROOT_DIR/rtl/fpga/sevenseg_4digit.sv" \
    "$ROOT_DIR/rtl/fpga/uart_rx_byte.sv" \
    "$ROOT_DIR/rtl/fpga/uart_tx_byte.sv" \
    "$ROOT_DIR/rtl/fpga/vehicle_tile_ingress.sv" \
    "$ROOT_DIR/rtl/fpga/vehicle_tile_result_tx.sv" \
]
foreach path $rtl_files { if {![file exists $path]} { error "Missing RTL source: $path" } }

create_project $PROJECT_NAME $BUILD_DIR -part $FPGA_PART
add_files $rtl_files
add_files -fileset constrs_1 "$ROOT_DIR/constraints/basys3_vehicle.xdc"
add_files -fileset sim_1 "$ROOT_DIR/sim/vehicle_tile_ingress_tb.sv"
set_property top vehicle_tile_ingress_tb [get_filesets sim_1]
set_property top soc_top_fpga_vehicle_tile [current_fileset]
set_property generic "WEIGHT_DIR=\"$WEIGHT_DIR\" SIGMOID_FILE=\"$WEIGHT_DIR/sigmoid_lut.hex\" UART_BAUD=3000000" [current_fileset]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

launch_runs synth_1 -jobs 6
wait_on_run synth_1
set synth_status [get_property STATUS [get_runs synth_1]]
puts "TILE SYNTHESIS: $synth_status"
if {![string match "*Complete*" $synth_status]} { error "Tile synthesis failed: $synth_status" }
open_run synth_1
report_utilization -file "$BUILD_DIR/synthesis_utilization.rpt"
report_timing_summary -file "$BUILD_DIR/synthesis_timing.rpt"
close_design

launch_runs impl_1 -to_step route_design -jobs 6
wait_on_run impl_1
set impl_status [get_property STATUS [get_runs impl_1]]
puts "TILE ROUTE: $impl_status"
if {![string match "*route_design Complete*" $impl_status] && ![string match "*Complete*" $impl_status]} {
    error "Tile routing failed: $impl_status"
}
open_run impl_1
report_utilization -file "$BUILD_DIR/implementation_utilization.rpt"
report_timing_summary -delay_type min_max -file "$BUILD_DIR/post_route_timing.rpt"
report_timing -delay_type max -max_paths 20 -file "$BUILD_DIR/top20_setup_paths.rpt"
report_timing -delay_type min -max_paths 20 -file "$BUILD_DIR/top20_hold_paths.rpt"
set setup_path [get_timing_paths -delay_type max -max_paths 1]
set hold_path [get_timing_paths -delay_type min -max_paths 1]
if {![llength $setup_path] || ![llength $hold_path]} { error "Missing routed setup/hold paths" }
set wns [get_property SLACK [lindex $setup_path 0]]
set whs [get_property SLACK [lindex $hold_path 0]]
puts "TILE POST-ROUTE WNS=$wns ns WHS=$whs ns"
if {$wns < 0.0 || $whs < 0.0} { error "Tile timing signoff failed; bitstream step skipped" }
close_design

launch_simulation -simset sim_1 -mode behavioral
run all
close_sim

launch_runs impl_1 -to_step write_bitstream -jobs 6
wait_on_run impl_1
set bit_status [get_property STATUS [get_runs impl_1]]
puts "TILE BITSTREAM: $bit_status"
if {![string match "*Complete*" $bit_status]} { error "Tile bitstream generation failed: $bit_status" }
set bit_file [file join $BUILD_DIR ${PROJECT_NAME}.runs impl_1 soc_top_fpga_vehicle_tile.bit]
if {![file exists $bit_file]} { error "Build reported success but bitstream is missing: $bit_file" }
puts "TILE BITSTREAM FILE: $bit_file"
puts "Build outputs and reports: $BUILD_DIR"

