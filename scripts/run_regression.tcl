set ROOT [file normalize [file join [file dirname [file normalize [info script]]] ..]]
set XPR [file join $ROOT build_uart_fix vivado riscv_adas_soc_recovery.xpr]
if {![file exists $XPR]} { error "Fresh recovery project not found: $XPR. Run RUN_FRESH_BUILD.bat first." }
open_project $XPR
foreach tb [list firmware_cnn_adas_tb adas_feature_reducer_tb adas_decision_tb uart_rx_byte_tb road_frame_parser_tb] {
    set_property top $tb [get_filesets sim_1]
    update_compile_order -fileset sim_1
    launch_simulation -simset sim_1 -mode behavioral
    run all
    close_sim
}
puts "ALL RTL REGRESSIONS COMPLETED. Check each testbench PASS message above."
close_project
exit 0
