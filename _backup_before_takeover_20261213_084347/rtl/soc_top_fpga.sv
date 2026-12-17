`timescale 1ns / 1ps

// Digilent Basys 3 FPGA demonstration shell around the RISC-V CNN ADAS SoC.
module soc_top_fpga #(
    parameter RAM_INIT_FILE = "",
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer UART_BAUD = 115_200,
    parameter integer SEG_ACTIVE_LOW = 1,
    parameter integer AN_ACTIVE_LOW = 1
)(
    input  logic       clk,
    input  logic       reset_btn, // active-high board pushbutton

    output logic [7:0] led,
    output logic [6:0] seg,
    output logic [3:0] an,
    output logic       dp,
    output logic       uart_tx
);
    // Use the Basys 3 100 MHz oscillator directly.  The previous MMCM/50 MHz
    // experiment created a large negative hold-slack burden during routing on
    // the user's Vivado build.  This baseline clock tree is the same topology
    // as the earlier implementation that successfully completed routing.
    logic resetn;
    (* ASYNC_REG = "TRUE" *) logic [1:0] reset_sync = 2'b00;

    // Asynchronous assertion, synchronous deassertion of the active-low SoC reset.
    always_ff @(posedge clk or posedge reset_btn) begin
        if (reset_btn)
            reset_sync <= 2'b00;
        else
            reset_sync <= {reset_sync[0], 1'b1};
    end
    assign resetn = reset_sync[1];

    // CPU and accelerator debug stay internal to the FPGA shell.
    logic [31:0] debug_pc;
    logic [31:0] debug_instruction;
    logic [31:0] debug_x1;
    logic [31:0] debug_x2;
    logic [31:0] debug_x3;

    logic cnn_start_event;
    logic [31:0] cnn_input_addr;
    logic [31:0] cnn_weight_addr;
    logic [31:0] cnn_output_addr;
    logic [15:0] cnn_input_width;
    logic [15:0] cnn_input_height;
    logic [15:0] cnn_input_channels;
    logic [15:0] cnn_output_channels;
    logic [7:0] cnn_kernel_size;
    logic [7:0] cnn_stride;
    logic [31:0] cnn_output_count_debug;

    logic adas_done_internal;
    logic adas_decision_internal;
    logic [2:0] adas_reason_internal;
    logic [7:0] adas_global_max_internal;
    logic [31:0] adas_activation_sum_internal;
    logic [31:0] adas_active_count_internal;

    logic run_active;
    logic run_seen;

    soc_top #(
        .RAM_INIT_FILE(RAM_INIT_FILE)
    ) soc_core (
        .clk                    (clk),
        .resetn                 (resetn),

        .debug_pc               (debug_pc),
        .debug_instruction      (debug_instruction),
        .debug_x1               (debug_x1),
        .debug_x2               (debug_x2),
        .debug_x3               (debug_x3),

        .cnn_accel_start        (cnn_start_event),
        .cnn_input_addr         (cnn_input_addr),
        .cnn_weight_addr        (cnn_weight_addr),
        .cnn_output_addr        (cnn_output_addr),
        .cnn_input_width        (cnn_input_width),
        .cnn_input_height       (cnn_input_height),
        .cnn_input_channels     (cnn_input_channels),
        .cnn_output_channels    (cnn_output_channels),
        .cnn_kernel_size        (cnn_kernel_size),
        .cnn_stride             (cnn_stride),
        .cnn_output_count_debug (cnn_output_count_debug),

        .adas_done              (adas_done_internal),
        .adas_decision          (adas_decision_internal),
        .adas_reason            (adas_reason_internal),
        .adas_global_max        (adas_global_max_internal),
        .adas_activation_sum    (adas_activation_sum_internal),
        .adas_active_count      (adas_active_count_internal)
    );

    // Keep a visible busy indicator and a sticky "firmware launched" LED.
    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            run_active <= 1'b0;
            run_seen   <= 1'b0;
        end
        else begin
            if (cnn_start_event) begin
                run_active <= 1'b1;
                run_seen   <= 1'b1;
            end
            else if (adas_done_internal) begin
                run_active <= 1'b0;
            end
        end
    end

    // LED map:
    //   LED0 busy, LED1 complete, LED2 ALERT, LED3 NORMAL,
    //   LED[6:4] ADAS reason bits, LED7 firmware has launched.
    always_comb begin
        led      = 8'd0;
        led[0]   = run_active;
        led[1]   = adas_done_internal;
        led[2]   = adas_done_internal && adas_decision_internal;
        led[3]   = adas_done_internal && !adas_decision_internal;
        led[6:4] = adas_reason_internal;
        led[7]   = run_seen;
    end

    // Display the pooled CNN output-vector count as decimal (0225 at completion).
    sevenseg_4digit #(
        .SEG_ACTIVE_LOW(SEG_ACTIVE_LOW),
        .AN_ACTIVE_LOW (AN_ACTIVE_LOW)
    ) display_inst (
        .clk   (clk),
        .resetn(resetn),
        .value (cnn_output_count_debug[7:0]),
        .seg   (seg),
        .an    (an),
        .dp    (dp)
    );

    // One ASCII/hex telemetry line is sent after the ADAS result is committed.
    uart_adas_reporter #(
        .CLK_FREQ_HZ(CLK_FREQ_HZ),
        .BAUD_RATE  (UART_BAUD)
    ) telemetry_inst (
        .clk               (clk),
        .resetn            (resetn),
        .adas_done         (adas_done_internal),
        .adas_decision     (adas_decision_internal),
        .adas_reason       (adas_reason_internal),
        .adas_global_max   (adas_global_max_internal),
        .adas_activation_sum(adas_activation_sum_internal),
        .adas_active_count (adas_active_count_internal),
        .output_count      (cnn_output_count_debug[7:0]),
        .uart_tx           (uart_tx)
    );
endmodule
