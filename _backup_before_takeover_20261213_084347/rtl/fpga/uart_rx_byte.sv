`timescale 1ns / 1ps

// 8-N-1 UART receiver for the Basys 3 USB-UART bridge.
module uart_rx_byte #(
    parameter integer CLOCKS_PER_BIT = 868
)(
    input  logic       clk,
    input  logic       resetn,
    input  logic       uart_rx,
    output logic [7:0] data,
    output logic       valid,
    output logic       framing_error
);
    localparam integer COUNT_W = (CLOCKS_PER_BIT < 2) ? 1 : $clog2(CLOCKS_PER_BIT);
    localparam integer HALF_BIT = CLOCKS_PER_BIT / 2;

    typedef enum logic [1:0] {IDLE, START_BIT, DATA_BITS, STOP_BIT} state_t;
    state_t state;
    (* ASYNC_REG = "TRUE" *) logic [1:0] rx_sync;
    logic [COUNT_W-1:0] bit_timer;
    logic [2:0] bit_index;
    logic [7:0] shift_reg;

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            rx_sync <= 2'b11;
        end else begin
            rx_sync <= {rx_sync[0], uart_rx};
        end
    end

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state         <= IDLE;
            bit_timer     <= '0;
            bit_index     <= '0;
            shift_reg     <= '0;
            data          <= '0;
            valid         <= 1'b0;
            framing_error <= 1'b0;
        end else begin
            valid         <= 1'b0;
            framing_error <= 1'b0;
            case (state)
                IDLE: begin
                    if (!rx_sync[1]) begin
                        bit_timer <= COUNT_W'(HALF_BIT - 1);
                        state <= START_BIT;
                    end
                end
                START_BIT: begin
                    if (bit_timer == 0) begin
                        if (!rx_sync[1]) begin
                            bit_timer <= COUNT_W'(CLOCKS_PER_BIT - 1);
                            bit_index <= 0;
                            state <= DATA_BITS;
                        end else begin
                            state <= IDLE;
                        end
                    end else bit_timer <= bit_timer - 1'b1;
                end
                DATA_BITS: begin
                    if (bit_timer == 0) begin
                        shift_reg[bit_index] <= rx_sync[1];
                        bit_timer <= COUNT_W'(CLOCKS_PER_BIT - 1);
                        if (bit_index == 3'd7) state <= STOP_BIT;
                        else bit_index <= bit_index + 1'b1;
                    end else bit_timer <= bit_timer - 1'b1;
                end
                STOP_BIT: begin
                    if (bit_timer == 0) begin
                        if (rx_sync[1]) begin
                            data <= shift_reg;
                            valid <= 1'b1;
                        end else begin
                            framing_error <= 1'b1;
                        end
                        state <= IDLE;
                    end else bit_timer <= bit_timer - 1'b1;
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
