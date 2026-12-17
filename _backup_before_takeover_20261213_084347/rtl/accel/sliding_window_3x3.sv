`timescale 1ns / 1ps

module sliding_window_3x3 #(
    parameter integer IMAGE_WIDTH  = 32,
    parameter integer IMAGE_HEIGHT = 32
)(
    input logic clk,
    input logic resetn,
    input  logic              pixel_valid,
    output logic              pixel_ready,
    input  logic signed [7:0] pixel,
    output logic [71:0] window_bus,
    output logic        window_valid,
    input logic window_ready,
    output logic [5:0] window_row,
    output logic [5:0] window_col,
    output logic frame_done
);

    logic signed [7:0] line1 [0:IMAGE_WIDTH-1];
    logic signed [7:0] line2 [0:IMAGE_WIDTH-1];
    logic [5:0] row;
    logic [5:0] col;
    logic signed [7:0] top_pixel;
    logic signed [7:0] middle_pixel;
    logic signed [7:0] top_a, top_b;
    logic signed [7:0] middle_a, middle_b;
    logic signed [7:0] bottom_a, bottom_b;
    integer i;
    logic window_pending;

    assign window_valid = window_pending;
    assign pixel_ready = !window_pending;

    always_comb begin
        top_pixel    = line2[col];
        middle_pixel = line1[col];
    end

    always_ff @(posedge clk) begin
        if (!resetn) begin
            row <= 6'd0; col <= 6'd0;
            top_a <= 8'sd0; top_b <= 8'sd0;
            middle_a <= 8'sd0; middle_b <= 8'sd0;
            bottom_a <= 8'sd0; bottom_b <= 8'sd0;
            window_bus <= 72'd0;
            window_pending <= 1'b0;
            window_row <= 6'd0; window_col <= 6'd0;
            frame_done <= 1'b0;
            for (i = 0; i < IMAGE_WIDTH; i = i + 1) begin
                line1[i] <= 8'sd0;
                line2[i] <= 8'sd0;
            end
        end else begin
            frame_done <= 1'b0;

            if (window_pending) begin
                if (window_ready) begin
                    window_pending <= 1'b0;
                    $display("[SLIDING] Window consumed at (%0d,%0d)", window_row, window_col);
                end
            end else begin
                if (pixel_valid && pixel_ready) begin
                    $display("[SLIDING] Received pixel %0d at (%0d,%0d)", pixel, row, col);

                    if ((row >= 2) && (col >= 2)) begin
                        window_bus[7:0]    <= top_a;
                        window_bus[15:8]   <= top_b;
                        window_bus[23:16]  <= top_pixel;
                        window_bus[31:24]  <= middle_a;
                        window_bus[39:32]  <= middle_b;
                        window_bus[47:40]  <= middle_pixel;
                        window_bus[55:48]  <= bottom_a;
                        window_bus[63:56]  <= bottom_b;
                        window_bus[71:64]  <= pixel;
                        window_row <= row - 2;
                        window_col <= col - 2;
                        window_pending <= 1'b1;
                        $display("[SLIDING] Window generated at (%0d,%0d)", row-2, col-2);
                    end

                    top_a <= top_b; top_b <= top_pixel;
                    middle_a <= middle_b; middle_b <= middle_pixel;
                    bottom_a <= bottom_b; bottom_b <= pixel;
                    line2[col] <= line1[col];
                    line1[col] <= pixel;

                    if ((row == IMAGE_HEIGHT - 1) && (col == IMAGE_WIDTH - 1)) begin
                        frame_done <= 1'b1;
                        row <= 6'd0; col <= 6'd0;
                    end else if (col == IMAGE_WIDTH - 1) begin
                        col <= 6'd0; row <= row + 6'd1;
                    end else begin
                        col <= col + 6'd1;
                    end
                end
            end
        end
    end
endmodule
