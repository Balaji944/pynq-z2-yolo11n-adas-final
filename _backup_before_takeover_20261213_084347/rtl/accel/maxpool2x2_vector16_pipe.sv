`timescale 1ns / 1ps

module maxpool2x2_vector16_pipe #(
    parameter integer INPUT_WIDTH  = 30,
    parameter integer INPUT_HEIGHT = 30,
    parameter integer BYPASS = 0 
)(
    input  logic clk,
    input  logic resetn,

    // ========================================================
    // INPUT
    // ========================================================

    input  logic [127:0] input_bus,
    input  logic         input_valid,
    output logic         input_ready,

    input logic [5:0]   input_row,
    input logic [5:0]   input_col,

    // ========================================================
    // OUTPUT
    // ========================================================

    output logic [127:0] output_bus,
    output logic         output_valid,
    input  logic         output_ready,

    output logic [5:0]   output_row,
    output logic [5:0]   output_col
);

    // ========================================================
    // Previous row storage
    // ========================================================

    logic [127:0] previous_row [0:INPUT_WIDTH-1];

    // Current row left neighbor

    logic [127:0] current_left;

    // ========================================================
    // PIPELINE STAGE 1
    //
    // max(A,B)
    // max(C,D)
    // ========================================================

    logic [127:0] stage1_top;
    logic [127:0] stage1_bottom;

    logic [5:0] stage1_row;
    logic [5:0] stage1_col;

    logic stage1_valid;

    // ========================================================
    // Input is accepted only when stage 1 and output are free.
    //
    // This is intentionally conservative.
    // Correctness first; throughput optimization comes later.
    // ========================================================

    assign input_ready =
        !stage1_valid && !output_valid;

    // ========================================================
    // Combinational stage-1 max operations
    //
    // Explicitly generate 16 independent channels.
    // ========================================================

    wire [127:0] top_pair;
    wire [127:0] bottom_pair;
    wire [5:0] left_col = (input_col == 0) ? 6'd0 : input_col - 6'd1;

    genvar g;

    generate

        for (g = 0; g < 16; g = g + 1) begin : GEN_STAGE1

            assign top_pair[g*8 +: 8] =
                ($signed(previous_row[left_col][g*8 +: 8]) >
                 $signed(previous_row[input_col][g*8 +: 8]))
                ?
                previous_row[left_col][g*8 +: 8]
                :
                previous_row[input_col][g*8 +: 8];

            assign bottom_pair[g*8 +: 8] =
                ($signed(current_left[g*8 +: 8]) >
                 $signed(input_bus[g*8 +: 8]))
                ?
                current_left[g*8 +: 8]
                :
                input_bus[g*8 +: 8];

        end

    endgenerate

    // ========================================================
    // Stage 2 combinational max
    // ========================================================

    wire [127:0] final_max;

    generate

        for (g = 0; g < 16; g = g + 1) begin : GEN_STAGE2

            assign final_max[g*8 +: 8] =
                ($signed(stage1_top[g*8 +: 8]) >
                 $signed(stage1_bottom[g*8 +: 8]))
                ?
                stage1_top[g*8 +: 8]
                :
                stage1_bottom[g*8 +: 8];

        end

    endgenerate

    // ========================================================
    // SEQUENTIAL CONTROL
    //
    // State progression:
    //
    // IDLE
    //   |
    //   | valid input
    //   v
    // STAGE1
    //   |
    //   | one cycle later
    //   v
    // OUTPUT
    //   |
    //   | output handshake
    //   v
    // IDLE
    //
    // This guarantees each pooling result is emitted exactly
    // once.
    // ========================================================

    integer i;

    always_ff @(posedge clk) begin

        if (!resetn) begin

            stage1_top <= 128'd0;
            stage1_bottom <= 128'd0;

            stage1_row <= 6'd0;
            stage1_col <= 6'd0;

            stage1_valid <= 1'b0;

            output_bus <= 128'd0;
            output_valid <= 1'b0;

            output_row <= 6'd0;
            output_col <= 6'd0;

            current_left <= 128'd0;

            for (i = 0; i < INPUT_WIDTH; i = i + 1)
                previous_row[i] <= 128'd0;

        end
        else begin

            // =================================================
            // OUTPUT HANDSHAKE
            // =================================================

            if (output_valid && output_ready) begin

                output_valid <= 1'b0;

            end

            // =================================================
            // STAGE 1 -> OUTPUT
            //
            // Only move once.
            // =================================================

            if (stage1_valid && !output_valid) begin

                output_bus <= final_max;

                output_row <= stage1_row;
                output_col <= stage1_col;

                output_valid <= 1'b1;

                stage1_valid <= 1'b0;

            end

            // =================================================
            // INPUT -> STAGE 1
            // =================================================

            if (input_valid && input_ready) begin

                // ------------------------------------------------
                // Update feature-map storage for EVERY position.
                // ------------------------------------------------

                // Keep the complete even row as the reference row for
                // the following odd row. Overwriting it on odd rows would
                // mix current-row data into the top half of the 2x2 window.
                if (!input_row[0])
                    previous_row[input_col] <= input_bus;

                current_left <= input_bus;

                // ------------------------------------------------
                // Only odd/odd positions generate a 2x2 result.
                // ------------------------------------------------

                if ((input_row > 0) &&
                    (input_col > 0) &&
                    input_row[0] &&
                    input_col[0]) begin

                    stage1_top <= top_pair;

                    stage1_bottom <= bottom_pair;

                    stage1_row <= (input_row - 1) >> 1;

                    stage1_col <= (input_col - 1) >> 1;

                    stage1_valid <= 1'b1;

                end

            end

        end

    end

endmodule
