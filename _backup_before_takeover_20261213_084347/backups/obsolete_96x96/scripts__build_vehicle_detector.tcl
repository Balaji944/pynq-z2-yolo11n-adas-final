# Isolated Basys 3 build for the RISC-V + image-upload vehicle detector.
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR [file normalize [file join $SCRIPT_DIR ..]]
set BUILD_DIR [file normalize [file join $ROOT_DIR build_detector vivado]]
if {[file exists $BUILD_DIR]} { error "Build directory already exists; inspect it or choose another path: $BUILD_DIR" }
file mkdir $BUILD_DIR
set_param general.maxThreads 2

set PROJECT_NAME soc_adas_vehicle
set PART xc7a35tcpg236-1
set WEIGHT_DIR [file normalize [file join $ROOT_DIR runs tiny_grid int8_full]]
set SIGMOID_FILE [file join $WEIGHT_DIR sigmoid_lut.hex]
foreach f [list [file join $WEIGHT_DIR conv1_weights.hex] $SIGMOID_FILE] {
    if {![file exists $f]} { error "Missing trained/exported detector weights: $f" }
}

create_project $PROJECT_NAME $BUILD_DIR -part $PART
set rtl_files [list \
  "$ROOT_DIR/rtl/soc_adas_vehicle_top.sv" \
  "$ROOT_DIR/rtl/soc_top.sv" \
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
  "$ROOT_DIR/rtl/accel/tiny_grid_detector_core.sv" \
  "$ROOT_DIR/rtl/adas/adas_feature_reducer.sv" \
  "$ROOT_DIR/rtl/adas/adas_decision.sv" \
  "$ROOT_DIR/rtl/adas/tiny_grid_box_decoder.sv" \
  "$ROOT_DIR/rtl/dma/dma_regs.sv" \
  "$ROOT_DIR/rtl/dma/simple_dma.sv" \
  "$ROOT_DIR/rtl/fpga/sevenseg_4digit.sv" \
  "$ROOT_DIR/rtl/fpga/uart_tx_byte.sv" \
  "$ROOT_DIR/rtl/fpga/uart_rx_byte.sv" \
  "$ROOT_DIR/rtl/fpga/road_frame_parser.sv" \
  "$ROOT_DIR/rtl/fpga/road_image_ingress.sv" \
  "$ROOT_DIR/rtl/fpga/road_detection_tx.sv" \
]
foreach f $rtl_files { if {![file exists $f]} { error "Missing RTL: $f" } }
add_files $rtl_files
set mem_file "$ROOT_DIR/firmware/fpga_test_data.mem"
if {![file exists $mem_file]} { error "Missing SoC RAM image: $mem_file" }
add_files $mem_file
set_property file_type {Memory Initialization Files} [get_files $mem_file]
set_property generic "RAM_INIT_FILE=\"$mem_file\" WEIGHT_DIR=\"$WEIGHT_DIR\" SIGMOID_FILE=\"$SIGMOID_FILE\"" [current_fileset]
add_files -fileset constrs_1 "$ROOT_DIR/constraints/basys3_vehicle.xdc"
set_property top soc_adas_vehicle_top [current_fileset]
update_compile_order -fileset sources_1

add_files -fileset sim_1 [list \
  "$ROOT_DIR/sim/firmware_cnn_adas_tb.sv" \
  "$ROOT_DIR/sim/adas_feature_reducer_tb.sv" \
  "$ROOT_DIR/sim/adas_decision_tb.sv" \
  "$ROOT_DIR/sim/uart_rx_byte_tb.sv" \
  "$ROOT_DIR/sim/road_frame_parser_tb.sv" \
]
set_property top firmware_cnn_adas_tb [get_filesets sim_1]
update_compile_order -fileset sim_1

launch_runs synth_1 -jobs 2
wait_on_run synth_1
set status [get_property STATUS [get_runs synth_1]]
if {![string match "*Complete*" $status]} { error "Synthesis failed: $status" }
open_run synth_1
report_utilization -file "$BUILD_DIR/synthesis_utilization.rpt"
report_timing_summary -file "$BUILD_DIR/synthesis_timing.rpt"
close_design

launch_runs impl_1 -to_step write_bitstream -jobs 1
wait_on_run impl_1
set status [get_property STATUS [get_runs impl_1]]
if {![string match "*Complete*" $status]} { error "Implementation failed: $status" }
open_run impl_1
report_utilization -file "$BUILD_DIR/implementation_utilization.rpt"
report_timing_summary -delay_type min_max -file "$BUILD_DIR/post_route_timing.rpt"
report_timing -delay_type max -max_paths 20 -file "$BUILD_DIR/setup_paths.rpt"
report_route_status -file "$BUILD_DIR/route_status.rpt"
report_drc -file "$BUILD_DIR/drc.rpt"
set path [get_timing_paths -delay_type max -max_paths 1]
if {[llength $path] == 0 || [get_property SLACK [lindex $path 0]] < 0.0} { error "Setup timing did not pass; do not program the FPGA." }
set hold_path [get_timing_paths -delay_type min -max_paths 1]
if {[llength $hold_path] == 0 || [get_property SLACK [lindex $hold_path 0]] < 0.0} { error "Hold timing did not pass; do not program the FPGA." }
set bit_file "$BUILD_DIR/${PROJECT_NAME}.runs/impl_1/soc_adas_vehicle_top.bit"
if {![file exists $bit_file]} { error "Bitstream missing: $bit_file" }
puts "TIMING SIGNOFF PASS; bitstream: $bit_file"
close_design
close_project
exit 0
