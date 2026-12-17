`timescale 1ns / 1ps

// 8-N-1 UART byte transmitter. The default parameters target a 100 MHz
// FPGA clock and 115200 baud; override them for boards with another clock.
module uart_tx_byte #(
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer BAUD_RATE   = 115_200
)(
    input  logic       clk,
    input  logic       resetn,
    input  logic       start,
    input  logic [7:0] data,
    output logic       tx,
    output logic       busy
);
    localparam integer CLKS_PER_BIT_RAW = CLK_FREQ_HZ / BAUD_RATE;
    localparam integer CLKS_PER_BIT = (CLKS_PER_BIT_RAW < 1) ? 1 : CLKS_PER_BIT_RAW;
    localparam integer COUNT_WIDTH = (CLKS_PER_BIT < 2) ? 1 : $clog2(CLKS_PER_BIT + 1);

    logic [COUNT_WIDTH-1:0] clk_count;
    logic [3:0] bit_index;
    logic [7:0] shift_reg;

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            tx        <= 1'b1;
            busy      <= 1'b0;
            clk_count <= '0;
            bit_index <= '0;
            shift_reg <= '0;
        end
        else if (!busy) begin
            tx <= 1'b1;
            if (start) begin
                // Start bit begins immediately; data is shifted LSB first.
                busy      <= 1'b1;
                tx        <= 1'b0;
                shift_reg <= data;
                bit_index <= 4'd0;
                clk_count <= CLKS_PER_BIT - 1;
            end
        end
        else if (clk_count != 0) begin
            clk_count <= clk_count - 1'b1;
        end
        else begin
            clk_count <= CLKS_PER_BIT - 1;
            if (bit_index < 4'd8) begin
                tx        <= shift_reg[0];
                shift_reg <= {1'b0, shift_reg[7:1]};
                bit_index <= bit_index + 1'b1;
            end
            else if (bit_index == 4'd8) begin
                tx        <= 1'b1; // stop bit
                bit_index <= 4'd9;
            end
            else begin
                tx   <= 1'b1;
                busy <= 1'b0;
            end
        end
    end
endmodule
