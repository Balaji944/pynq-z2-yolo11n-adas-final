`timescale 1ns / 1ps

// ============================================================
// 16-Lane ReLU + Requantization
//
// Input:
//     16 signed INT32 convolution accumulators
//
// Processing:
//
//     1. ReLU
//          x < 0 -> 0
//
//     2. Arithmetic right shift
//          x >> SHIFT
//
//     3. Saturation
//          > 127 -> 127
//          < 0   -> 0
//
// Output:
//     16 unsigned/signed INT8 activation values.
//
// Packed format:
//
//     input_bus[31:0]      = lane 0
//     input_bus[63:32]     = lane 1
//     ...
//     input_bus[511:480]   = lane 15
//
//     output_bus[7:0]      = lane 0
//     output_bus[15:8]     = lane 1
//     ...
//     output_bus[127:120]  = lane 15
//
// ============================================================

module relu_quantize #(
    parameter integer SHIFT = 4
)(
    input logic [511:0] input_bus,

    output logic [127:0] output_bus
);

    integer i;

    logic signed [31:0] acc_value;
    logic signed [31:0] relu_value;
    logic signed [31:0] scaled_value;

    always_comb begin

        output_bus = 128'd0;

        for (i = 0; i < 16; i = i + 1) begin

            // ------------------------------------------------
            // Read one INT32 accumulator.
            // ------------------------------------------------

            acc_value = $signed(input_bus[i*32 +: 32]);

            // ------------------------------------------------
            // ReLU
            // ------------------------------------------------

            if (acc_value < 0)
                relu_value = 32'sd0;
            else
                relu_value = acc_value;

            // ------------------------------------------------
            // Requantization
            //
            // Arithmetic right shift.
            // SHIFT represents the scale factor:
            //
            //     activation ≈ accumulator / 2^SHIFT
            // ------------------------------------------------

            scaled_value = relu_value >>> SHIFT;

            // ------------------------------------------------
            // Saturation to INT8 positive range.
            //
            // ReLU already guarantees scaled_value >= 0.
            // ------------------------------------------------

            if (scaled_value > 32'sd127)
                output_bus[i*8 +: 8] = 8'd127;

            else
                output_bus[i*8 +: 8] = scaled_value[7:0];

        end

    end

endmodule
