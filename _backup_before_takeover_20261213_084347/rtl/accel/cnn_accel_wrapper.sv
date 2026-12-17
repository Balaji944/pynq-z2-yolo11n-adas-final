`timescale 1ns / 1ps

module cnn_accel_wrapper (
    input logic clk,
    input logic resetn,

    // Custom Instruction Interface
    input  logic        cnn_cmd_valid,
    input  logic [2:0]  cnn_funct3,
    input  logic [31:0] cnn_rs1_data,
    input  logic [31:0] cnn_rs2_data,
    output logic [31:0] cnn_rd_data,
    output logic        cnn_ready,

    // ADAS Configuration (Hardcoded for streamlined top-level)
    input logic [7:0]   adas_max_threshold,
    input logic [31:0]  adas_sum_threshold,
    input logic [31:0]  adas_active_threshold,
    input logic [2:0]   adas_enable_mask,

    // Shared memory write master (Output Writer)
    output logic        mem_wr_valid,
    output logic [31:0] mem_wr_addr,
    output logic [31:0] mem_wr_data,
    output logic [3:0]  mem_wr_strb,
    input  logic        mem_wr_ready,

    // FPGA-visible status and telemetry
    output logic        cnn_start_event,
    output logic        adas_done,
    output logic        adas_decision,
    output logic [2:0]  adas_reason,
    output logic [7:0]  adas_global_max,
    output logic [31:0] adas_activation_sum,
    output logic [31:0] adas_active_count,

    // Existing memory/output telemetry
    output logic [31:0] output_count_debug,
    output logic [31:0] output_addr_debug
);

    logic [31:0] output_addr;
    logic output_writer_start;

    // This is the accepted custom-instruction event that actually
    // starts the output writer and ADAS reduction for a new frame.
    assign cnn_start_event = output_writer_start;
    assign output_addr_debug = output_addr;

    // Weights
    logic [127:0] weights_tap0; logic [127:0] weights_tap1; logic [127:0] weights_tap2;
    logic [127:0] weights_tap3; logic [127:0] weights_tap4; logic [127:0] weights_tap5;
    logic [127:0] weights_tap6; logic [127:0] weights_tap7; logic [127:0] weights_tap8;

    wire [3:0] tap_sel = cnn_rs2_data[5:2];
    wire [1:0] sub_sel = cnn_rs2_data[1:0];

    // CNN signals
    logic pixel_valid, pixel_ready;
    logic [7:0] pixel;
    
    logic [127:0] cnn_output_bus;
    logic cnn_output_valid, cnn_output_ready;
    logic [5:0] cnn_output_row, cnn_output_col;

    // Command Decode
    assign pixel_valid = (cnn_cmd_valid && cnn_funct3 == 3'b001);
    assign pixel = cnn_rs1_data[7:0];

    assign cnn_ready = (cnn_funct3 == 3'b001) ? pixel_ready : 1'b1;

    always_comb begin
        cnn_rd_data = 32'd0;
        if (cnn_funct3 == 3'b011) begin
            cnn_rd_data[0] = adas_done;
            cnn_rd_data[1] = adas_decision;
        end
    end

    // State & Config Update
    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            output_addr <= 32'd0;
            output_writer_start <= 1'b0;
            weights_tap0 <= '0; weights_tap1 <= '0; weights_tap2 <= '0;
            weights_tap3 <= '0; weights_tap4 <= '0; weights_tap5 <= '0;
            weights_tap6 <= '0; weights_tap7 <= '0; weights_tap8 <= '0;
        end else begin
            output_writer_start <= 1'b0; // pulse

            if (cnn_cmd_valid && cnn_ready) begin
                if (cnn_funct3 == 3'b000) begin
                    case (tap_sel)
                        4'd0: weights_tap0[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd1: weights_tap1[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd2: weights_tap2[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd3: weights_tap3[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd4: weights_tap4[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd5: weights_tap5[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd6: weights_tap6[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd7: weights_tap7[sub_sel*32 +: 32] <= cnn_rs1_data;
                        4'd8: weights_tap8[sub_sel*32 +: 32] <= cnn_rs1_data;
                    endcase
                end
                else if (cnn_funct3 == 3'b010) begin
                    output_addr <= cnn_rs1_data;
                    output_writer_start <= 1'b1;
                end
            end
        end
    end

    cnn_layer1_dsp_pipelined cnn_inst (
        .clk           (clk),
        .resetn        (resetn),
        .pixel_valid   (pixel_valid),
        .pixel_ready   (pixel_ready),
        .pixel         (pixel),
        .weights_tap0  (weights_tap0),
        .weights_tap1  (weights_tap1),
        .weights_tap2  (weights_tap2),
        .weights_tap3  (weights_tap3),
        .weights_tap4  (weights_tap4),
        .weights_tap5  (weights_tap5),
        .weights_tap6  (weights_tap6),
        .weights_tap7  (weights_tap7),
        .weights_tap8  (weights_tap8),
        .output_valid  (cnn_output_valid),
        .output_ready  (cnn_output_ready),
        .output_bus    (cnn_output_bus),
        .output_row    (cnn_output_row),
        .output_col    (cnn_output_col)
    );

    logic output_writer_data_ready;
    assign cnn_output_ready = output_writer_data_ready;

    cnn_output_writer output_writer_inst (
        .clk               (clk),
        .resetn            (resetn),
        .start             (output_writer_start),
        .base_addr         (output_addr),
        .vector_count      (32'd225),
        .busy              (),
        .done              (),
        .error             (),
        .data_valid_vector (cnn_output_bus),
        .data_valid        (cnn_output_valid),
        .data_ready        (output_writer_data_ready),
        .mem_wr_valid      (mem_wr_valid),
        .mem_wr_addr       (mem_wr_addr),
        .mem_wr_data       (mem_wr_data),
        .mem_wr_strb       (mem_wr_strb),
        .mem_wr_ready      (mem_wr_ready)
    );

    logic [31:0] output_count;
    
    // Wire up the debug port
    assign output_count_debug = output_count;

    always_ff @(posedge clk) begin
        if (!resetn || output_writer_start) output_count <= 0;
        else if (cnn_output_valid && output_writer_data_ready) output_count <= output_count + 1;
    end

    logic adas_feature_fire, adas_last_vector;
    assign adas_feature_fire = cnn_output_valid && output_writer_data_ready;
    assign adas_last_vector = adas_feature_fire && (output_count == 32'd224);

    adas_feature_reducer adas_reducer_inst (
        .clk               (clk),
        .resetn            (resetn),
        .start             (output_writer_start),
        .feature_bus       (cnn_output_bus),
        .feature_valid     (cnn_output_valid),
        .feature_fire      (adas_feature_fire),
        .last_vector       (adas_last_vector),
        .busy              (),
        .done              (adas_done),
        .global_max        (adas_global_max),
        .activation_sum    (adas_activation_sum),
        .active_count      (adas_active_count)
    );

    adas_decision adas_decision_inst (
        .global_max        (adas_global_max),
        .activation_sum    (adas_activation_sum),
        .active_count      (adas_active_count),
        .max_threshold     (adas_max_threshold),
        .sum_threshold     (adas_sum_threshold),
        .active_threshold  (adas_active_threshold),
        .enable_mask       (adas_enable_mask),
        .decision          (adas_decision),
        .alert             (),
        .reason            (adas_reason)
    );

endmodule
