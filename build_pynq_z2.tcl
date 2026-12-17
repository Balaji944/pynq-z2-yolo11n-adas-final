set proj_name "pynq_z2_adas"
set proj_dir  [file normalize "./build_pynq_z2"]
set part_name "xc7z020clg400-1"

set weight_abs  [file normalize "./runs/vehicle_tile/int8"]
set sigmoid_abs [file normalize "./runs/vehicle_tile/int8/sigmoid_lut.hex"]

file mkdir $proj_dir
file mkdir "$proj_dir/out"

create_project $proj_name $proj_dir -part $part_name -force

# 1. Add reused RTL sources, AXI4-Stream wrapper, and .hex weight files
set rtl_list [concat \
    [glob -nocomplain [file normalize "./rtl/accel/*.sv"]] \
    [list [file normalize "./rtl/adas/vehicle_tile_box_decoder.sv"]] \
    [list [file normalize "./rtl/axis_vehicle_cnn_core.sv"]] \
    [list [file normalize "./rtl/axis_vehicle_cnn_top.v"]] \
]
add_files -norecurse $rtl_list

set hex_list [glob -nocomplain "$weight_abs/*.hex"]
if {[llength $hex_list] > 0} {
    add_files -norecurse $hex_list
}

set_property top axis_vehicle_cnn_top [current_fileset]
update_compile_order -fileset sources_1

# 2. Create Zynq-7000 + AXI DMA Block Design (version-agnostic IP lookup)
create_bd_design "design_1"

set ps7_vlnv [lindex [get_ipdefs xilinx.com:ip:processing_system7:*] 0]
set dma_vlnv [lindex [get_ipdefs xilinx.com:ip:axi_dma:*] 0]

create_bd_cell -type ip -vlnv $ps7_vlnv processing_system7_0
set_property -dict [list \
    CONFIG.PCW_FPGA0_PERIPHERAL_FREQMHZ {100} \
    CONFIG.PCW_USE_M_AXI_GP0 {1} \
    CONFIG.PCW_USE_S_AXI_HP0 {1} \
    CONFIG.PCW_S_AXI_HP0_DATA_WIDTH {64} \
    CONFIG.PCW_UIPARAM_DDR_PARTNO {MT41K256M16 RE-15E} \
    CONFIG.PCW_UIPARAM_DDR_BUS_WIDTH {16 Bit} \
] [get_bd_cells processing_system7_0]

create_bd_cell -type ip -vlnv $dma_vlnv axi_dma_0
set_property -dict [list \
    CONFIG.c_include_sg {0} \
    CONFIG.c_sg_include_stscntrl_strm {0} \
    CONFIG.c_m_axi_mm2s_data_width {64} \
    CONFIG.c_m_axis_mm2s_tdata_width {32} \
    CONFIG.c_mm2s_burst_size {16} \
    CONFIG.c_m_axi_s2mm_data_width {64} \
    CONFIG.c_s_axis_s2mm_tdata_width {32} \
    CONFIG.c_s2mm_burst_size {16} \
    CONFIG.c_sg_length_width {20} \
] [get_bd_cells axi_dma_0]

create_bd_cell -type module -reference axis_vehicle_cnn_top axis_vehicle_cnn_0
set_property -dict [list \
    CONFIG.WEIGHT_DIR $weight_abs \
    CONFIG.SIGMOID_FILE $sigmoid_abs \
] [get_bd_cells axis_vehicle_cnn_0]

connect_bd_intf_net [get_bd_intf_pins axi_dma_0/M_AXIS_MM2S] [get_bd_intf_pins axis_vehicle_cnn_0/s_axis]
connect_bd_intf_net [get_bd_intf_pins axis_vehicle_cnn_0/m_axis] [get_bd_intf_pins axi_dma_0/S_AXIS_S2MM]

apply_bd_automation -rule xilinx.com:bd_rule:processing_system7 -config {make_external "FIXED_IO, DDR" Master "Disable" Slave "Disable"} [get_bd_cells processing_system7_0]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config {Clk_master {/processing_system7_0/FCLK_CLK0 (100 MHz)} Clk_slave {Auto} Clk_xbar {Auto} Master {/processing_system7_0/M_AXI_GP0} Slave {/axi_dma_0/S_AXI_LITE} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} [get_bd_intf_pins axi_dma_0/S_AXI_LITE]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config {Clk_master {/processing_system7_0/FCLK_CLK0 (100 MHz)} Clk_slave {Auto} Clk_xbar {Auto} Master {/axi_dma_0/M_AXI_MM2S} Slave {/processing_system7_0/S_AXI_HP0} ddr_seg {Auto} intc_ip {New AXI Interconnect} master_apm {0}} [get_bd_intf_pins processing_system7_0/S_AXI_HP0]
apply_bd_automation -rule xilinx.com:bd_rule:axi4 -config {Clk_master {/processing_system7_0/FCLK_CLK0 (100 MHz)} Clk_slave {/processing_system7_0/FCLK_CLK0 (100 MHz)} Clk_xbar {/processing_system7_0/FCLK_CLK0 (100 MHz)} Master {/axi_dma_0/M_AXI_S2MM} Slave {/processing_system7_0/S_AXI_HP0} ddr_seg {Auto} intc_ip {/axi_mem_intercon} master_apm {0}} [get_bd_intf_pins axi_dma_0/M_AXI_S2MM]

connect_bd_net [get_bd_pins processing_system7_0/FCLK_CLK0] [get_bd_pins axis_vehicle_cnn_0/aclk]
set rst_pin [get_bd_pins -of_objects [get_bd_cells -filter {VLNV =~ "*proc_sys_reset*"}] -filter {NAME == peripheral_aresetn}]
connect_bd_net $rst_pin [get_bd_pins axis_vehicle_cnn_0/aresetn]

validate_bd_design
save_bd_design

set bd_file [get_files "*design_1.bd"]
make_wrapper -files $bd_file -top
set wrap_file [lindex [glob -nocomplain "$proj_dir/$proj_name.gen/sources_1/bd/design_1/hdl/design_1_wrapper.v" "$proj_dir/$proj_name.srcs/sources_1/bd/design_1/hdl/design_1_wrapper.v"] 0]
add_files -norecurse $wrap_file
set_property top design_1_wrapper [current_fileset]
update_compile_order -fileset sources_1

# 3. Run Synthesis, Implementation, and Bitstream Generation
launch_runs synth_1 -jobs 8
wait_on_run synth_1
if {[get_property PROGRESS [get_runs synth_1]] != "100%"} {
    error "Synthesis failed! Check $proj_dir/$proj_name.runs/synth_1/runme.log"
}

launch_runs impl_1 -to_step write_bitstream -jobs 8
wait_on_run impl_1
if {[get_property PROGRESS [get_runs impl_1]] != "100%"} {
    error "Implementation/Bitstream failed! Check $proj_dir/$proj_name.runs/impl_1/runme.log"
}

# Report timing & resource summary
open_run impl_1
report_timing_summary -file "$proj_dir/out/timing_summary.rpt"
report_utilization -file "$proj_dir/out/utilization.rpt"

set bit_src "$proj_dir/$proj_name.runs/impl_1/design_1_wrapper.bit"
set hwh_src [lindex [glob -nocomplain "$proj_dir/$proj_name.gen/sources_1/bd/design_1/hw_handoff/design_1.hwh" "$proj_dir/$proj_name.srcs/sources_1/bd/design_1/hw_handoff/design_1.hwh"] 0]

file copy -force $bit_src "$proj_dir/out/pynq_adas_detector.bit"
file copy -force $hwh_src "$proj_dir/out/pynq_adas_detector.hwh"
puts "=================================================================="
puts "SUCCESS: Exported pynq_adas_detector.bit and pynq_adas_detector.hwh"
puts "Location: $proj_dir/out/"
puts "=================================================================="