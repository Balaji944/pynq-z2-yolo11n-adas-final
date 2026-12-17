# Isolated UART tile-ingress RTL regression; does not touch existing projects.
set SCRIPT_DIR [file dirname [file normalize [info script]]]
set ROOT_DIR [file normalize [file join $SCRIPT_DIR ..]]
set SIM_DIR [file normalize [file join $ROOT_DIR build_vehicle_tile sim]]
if {[file exists $SIM_DIR]} {
    error "Tile regression output already exists; preserve it and choose a fresh folder: $SIM_DIR"
}
create_project vehicle_tile_ingress_sim $SIM_DIR -part xc7a35tcpg236-1
add_files -fileset sources_1 [list \
    "$ROOT_DIR/rtl/fpga/uart_rx_byte.sv" \
    "$ROOT_DIR/rtl/fpga/vehicle_tile_ingress.sv" \
]
add_files -fileset sim_1 "$ROOT_DIR/sim/vehicle_tile_ingress_tb.sv"
set_property top vehicle_tile_ingress_tb [get_filesets sim_1]
update_compile_order -fileset sim_1
launch_simulation -simset sim_1 -mode behavioral
run all
close_sim
puts "Tile ingress regression completed; confirm PASS output above."
close_project
