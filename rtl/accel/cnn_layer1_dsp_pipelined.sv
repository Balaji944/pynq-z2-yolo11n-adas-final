`timescale 1ns / 1ps

module cnn_layer1_dsp_pipelined #(
    parameter integer QUANT_SHIFT = 0
)(
    input logic clk,
    input logic resetn,

    // Input image stream
    input  logic              pixel_valid,
    output logic              pixel_ready,
    input  logic signed [7:0] pixel,

    // 16 filters × 9 taps
    input logic [127:0] weights_tap0,
    input logic [127:0] weights_tap1,
    input logic [127:0] weights_tap2,
    input logic [127:0] weights_tap3,
    input logic [127:0] weights_tap4,
    input logic [127:0] weights_tap5,
    input logic [127:0] weights_tap6,
    input logic [127:0] weights_tap7,
    input logic [127:0] weights_tap8,

    // Final output
    output logic        output_valid,
    input  logic        output_ready,
    output logic [127:0] output_bus,
    output logic [5:0] output_row,
    output logic [5:0] output_col
);

    // DSP convolution
    logic [511:0] conv_output_bus;
    logic         conv_output_valid;
    logic         conv_output_ready;
    logic [5:0]   conv_output_row;
    logic [5:0]   conv_output_col;
    logic         conv_window_ready;
    logic         conv_busy;
    logic         conv_done;

    cnn_conv3x3_16mac_stream_dsp conv_inst (
        .clk          (clk),
        .resetn       (resetn),
        .pixel_valid  (pixel_valid),
        .pixel_ready  (pixel_ready),
        .pixel        (pixel),
        .weights_tap0 (weights_tap0),
        .weights_tap1 (weights_tap1),
        .weights_tap2 (weights_tap2),
        .weights_tap3 (weights_tap3),
        .weights_tap4 (weights_tap4),
        .weights_tap5 (weights_tap5),
        .weights_tap6 (weights_tap6),
        .weights_tap7 (weights_tap7),
        .weights_tap8 (weights_tap8),
        .window_ready (conv_window_ready),
        .output_bus   (conv_output_bus),
        .output_valid (conv_output_valid),
        .output_ready (conv_output_ready),
        .output_row   (conv_output_row),
        .output_col   (conv_output_col),
        .busy         (conv_busy),
        .done         (conv_done)
    );

    // FIFO (depth increased to 16 to reduce stalls)
    logic [511:0] fifo_data;
    logic [5:0]   fifo_row;
    logic [5:0]   fifo_col;
    logic         fifo_valid;
    logic         fifo_ready;
    logic         fifo_in_ready;

    feature_vector_fifo #(
        .DEPTH(16)
    ) feature_fifo (
        .clk       (clk),
        .resetn    (resetn),
        .in_data   (conv_output_bus),
        .in_row    (conv_output_row),
        .in_col    (conv_output_col),
        .in_valid  (conv_output_valid),
        .in_ready  (fifo_in_ready),
        .out_data  (fifo_data),
        .out_row   (fifo_row),
        .out_col   (fifo_col),
        .out_valid (fifo_valid),
        .out_ready (fifo_ready),
        .count     ()
    );

    assign conv_output_ready = fifo_in_ready;

    // ReLU / Quantization
    logic [127:0] quantized_data;

    relu_quantize #(
        .SHIFT(QUANT_SHIFT)
    ) quant_inst (
        .input_bus  (fifo_data),
        .output_bus (quantized_data)
    );

    // ============================================================
    // 2x2 max-pooling, stride 2
    // 30x30 valid-convolution map -> 15x15 output map (225 vectors).
    // Back-pressure is propagated from the output writer through the
    // pooler into the feature FIFO and convolution pipeline.
    // ============================================================

    logic pool_input_ready;

    maxpool2x2_vector16_pipe #(
        .INPUT_WIDTH (30),
        .INPUT_HEIGHT(30),
        .BYPASS      (0)
    ) pool_inst (
        .clk         (clk),
        .resetn      (resetn),
        .input_bus   (quantized_data),
        .input_valid (fifo_valid),
        .input_ready (pool_input_ready),
        .input_row   (fifo_row),
        .input_col   (fifo_col),
        .output_bus  (output_bus),
        .output_valid(output_valid),
        .output_ready(output_ready),
        .output_row  (output_row),
        .output_col  (output_col)
    );

    assign fifo_ready = pool_input_ready;

endmodule
