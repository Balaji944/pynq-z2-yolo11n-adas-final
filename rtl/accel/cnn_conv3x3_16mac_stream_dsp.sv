`timescale 1ns / 1ps

module cnn_conv3x3_16mac_stream_dsp (
    input logic clk, resetn,
    input logic pixel_valid, output logic pixel_ready,
    input logic signed [7:0] pixel,
    input logic [127:0] weights_tap0, weights_tap1, weights_tap2,
    input logic [127:0] weights_tap3, weights_tap4, weights_tap5,
    input logic [127:0] weights_tap6, weights_tap7, weights_tap8,
    output logic window_ready,
    output logic [511:0] output_bus,
    output logic output_valid,
    input logic output_ready,
    output logic [5:0] output_row, output_col,
    output logic busy, done
);

    logic [71:0] window_bus; logic window_valid;
    logic [5:0] window_row, window_col; logic frame_done_unused;

    sliding_window_3x3 window_gen (
        .clk, .resetn, .pixel_valid, .pixel_ready, .pixel,
        .window_bus, .window_valid, .window_ready,
        .window_row, .window_col, .frame_done(frame_done_unused)
    );

    localparam S_IDLE = 1'd0, S_MAC = 1'd1;
    logic state;
    logic [71:0] active_window;
    logic [5:0] active_row, active_col;
    logic [3:0] tap;
    logic signed [7:0] current_pixel;
    logic signed [7:0] current_weight [0:15];
    integer i;
    (* use_dsp = "yes" *) logic signed [15:0] product [0:15];
    logic signed [31:0] accumulator [0:15];

    always_comb begin
        case (tap)
            4'd0: current_pixel = $signed(active_window[7:0]);
            4'd1: current_pixel = $signed(active_window[15:8]);
            4'd2: current_pixel = $signed(active_window[23:16]);
            4'd3: current_pixel = $signed(active_window[31:24]);
            4'd4: current_pixel = $signed(active_window[39:32]);
            4'd5: current_pixel = $signed(active_window[47:40]);
            4'd6: current_pixel = $signed(active_window[55:48]);
            4'd7: current_pixel = $signed(active_window[63:56]);
            4'd8: current_pixel = $signed(active_window[71:64]);
            default: current_pixel = 8'sd0;
        endcase
    end

    always_comb begin
        for (i = 0; i < 16; i = i + 1) begin
            case (tap)
                4'd0: current_weight[i] = $signed(weights_tap0[i*8 +: 8]);
                4'd1: current_weight[i] = $signed(weights_tap1[i*8 +: 8]);
                4'd2: current_weight[i] = $signed(weights_tap2[i*8 +: 8]);
                4'd3: current_weight[i] = $signed(weights_tap3[i*8 +: 8]);
                4'd4: current_weight[i] = $signed(weights_tap4[i*8 +: 8]);
                4'd5: current_weight[i] = $signed(weights_tap5[i*8 +: 8]);
                4'd6: current_weight[i] = $signed(weights_tap6[i*8 +: 8]);
                4'd7: current_weight[i] = $signed(weights_tap7[i*8 +: 8]);
                4'd8: current_weight[i] = $signed(weights_tap8[i*8 +: 8]);
                default: current_weight[i] = 8'sd0;
            endcase
        end
    end

    always_comb begin
        for (i = 0; i < 16; i = i + 1)
            product[i] = current_pixel * current_weight[i];
    end

    assign window_ready =
        ((state == S_IDLE) && ((!output_valid) || output_ready)) ||
        ((state == S_MAC) && (tap == 4'd8) && ((!output_valid) || output_ready));

    always_ff @(posedge clk) begin
        if (!resetn) begin
            state <= S_IDLE;
            active_window <= 72'd0;
            active_row <= 6'd0; active_col <= 6'd0;
            tap <= 4'd0;
            output_bus <= 512'd0;
            output_valid <= 1'b0;
            output_row <= 6'd0; output_col <= 6'd0;
            busy <= 1'b0; done <= 1'b0;
            for (i = 0; i < 16; i = i + 1) accumulator[i] <= 32'sd0;
        end else begin
            done <= 1'b0;
            case (state)
                S_IDLE: begin
                    busy <= 1'b0;
                    if (output_valid && output_ready) begin
                        output_valid <= 1'b0;
                        done <= 1'b1;
                    end
                    if (window_valid && window_ready) begin
                        $display("[CONV] Accepting window at (%0d,%0d)", window_row, window_col);
                        active_window <= window_bus;
                        active_row <= window_row;
                        active_col <= window_col;
                        tap <= 4'd0;
                        for (i = 0; i < 16; i = i + 1) accumulator[i] <= 32'sd0;
                        busy <= 1'b1;
                        state <= S_MAC;
                    end
                end
                S_MAC: begin
                    busy <= 1'b1;
                    if (output_valid && output_ready) begin
                        output_valid <= 1'b0;
                        done <= 1'b1;
                    end
                    if (tap != 4'd8) begin
                        for (i = 0; i < 16; i = i + 1)
                            accumulator[i] <= accumulator[i] + product[i];
                        tap <= tap + 4'd1;
                    end else begin
                        for (i = 0; i < 16; i = i + 1) begin
                            accumulator[i] <= accumulator[i] + product[i];
                            output_bus[i*32 +: 32] <= accumulator[i] + product[i];
                        end
                        output_row <= active_row;
                        output_col <= active_col;
                        output_valid <= 1'b1;
                        $display("[CONV] Output generated at (%0d,%0d)", active_row, active_col);
                        if (window_valid && window_ready) begin
                            active_window <= window_bus;
                            active_row <= window_row;
                            active_col <= window_col;
                            tap <= 4'd0;
                            for (i = 0; i < 16; i = i + 1) accumulator[i] <= 32'sd0;
                            busy <= 1'b1;
                            state <= S_MAC;
                        end else begin
                            busy <= 1'b0;
                            state <= S_IDLE;
                        end
                    end
                end
                default: begin
                    state <= S_IDLE;
                    busy <= 1'b0;
                    output_valid <= 1'b0;
                end
            endcase
        end
    end
endmodule
