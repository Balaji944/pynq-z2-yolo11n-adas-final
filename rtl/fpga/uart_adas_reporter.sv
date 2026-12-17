`timescale 1ns / 1ps

// Sends one fixed-width ASCII telemetry record when ADAS completion rises.
// Hex fields keep the hardware formatter small; the host dashboard decodes them.
module uart_adas_reporter #(
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer BAUD_RATE   = 115_200
)(
    input  logic        clk,
    input  logic        resetn,
    input  logic        adas_done,
    input  logic        adas_decision,
    input  logic [2:0]  adas_reason,
    input  logic [7:0]  adas_global_max,
    input  logic [31:0] adas_activation_sum,
    input  logic [31:0] adas_active_count,
    input  logic [7:0]  output_count,
    output logic        uart_tx
);
    localparam integer REPORT_LENGTH = 68;
    localparam logic [8*REPORT_LENGTH-1:0] REPORT_TEMPLATE =
        "ADAS,DEC=0,REASON=0,MAX=00,SUM=00000000,ACTIVE=00000000,VECTORS=00\r\n";

    localparam logic [1:0] IDLE      = 2'd0;
    localparam logic [1:0] WAIT_BUSY = 2'd1;
    localparam logic [1:0] WAIT_DONE = 2'd2;

    logic done_d;
    logic pending;
    logic [1:0] state;
    logic [6:0] char_index;
    logic latched_decision;
    logic [2:0] latched_reason;
    logic [7:0] latched_max;
    logic [31:0] latched_sum;
    logic [31:0] latched_active;
    logic [7:0] latched_count;

    logic tx_start;
    logic [7:0] tx_data;
    logic tx_busy;

    function automatic logic [7:0] hex_ascii(input logic [3:0] nibble);
        begin
            if (nibble < 4'd10)
                hex_ascii = 8'h30 + nibble;
            else
                hex_ascii = 8'h41 + (nibble - 4'd10);
        end
    endfunction

    function automatic logic [7:0] report_char(input logic [6:0] index);
        begin
            case (index)
                7'd9:  report_char = hex_ascii({3'b000, latched_decision});
                7'd18: report_char = hex_ascii({1'b0, latched_reason});
                7'd24: report_char = hex_ascii(latched_max[7:4]);
                7'd25: report_char = hex_ascii(latched_max[3:0]);
                7'd31: report_char = hex_ascii(latched_sum[31:28]);
                7'd32: report_char = hex_ascii(latched_sum[27:24]);
                7'd33: report_char = hex_ascii(latched_sum[23:20]);
                7'd34: report_char = hex_ascii(latched_sum[19:16]);
                7'd35: report_char = hex_ascii(latched_sum[15:12]);
                7'd36: report_char = hex_ascii(latched_sum[11:8]);
                7'd37: report_char = hex_ascii(latched_sum[7:4]);
                7'd38: report_char = hex_ascii(latched_sum[3:0]);
                7'd47: report_char = hex_ascii(latched_active[31:28]);
                7'd48: report_char = hex_ascii(latched_active[27:24]);
                7'd49: report_char = hex_ascii(latched_active[23:20]);
                7'd50: report_char = hex_ascii(latched_active[19:16]);
                7'd51: report_char = hex_ascii(latched_active[15:12]);
                7'd52: report_char = hex_ascii(latched_active[11:8]);
                7'd53: report_char = hex_ascii(latched_active[7:4]);
                7'd54: report_char = hex_ascii(latched_active[3:0]);
                7'd64: report_char = hex_ascii(latched_count[7:4]);
                7'd65: report_char = hex_ascii(latched_count[3:0]);
                7'd66: report_char = 8'h0D;
                7'd67: report_char = 8'h0A;
                default: report_char = REPORT_TEMPLATE[(8*(REPORT_LENGTH-1-index)) +: 8];
            endcase
        end
    endfunction

    uart_tx_byte #(
        .CLK_FREQ_HZ(CLK_FREQ_HZ),
        .BAUD_RATE(BAUD_RATE)
    ) uart_tx_inst (
        .clk   (clk),
        .resetn(resetn),
        .start (tx_start),
        .data  (tx_data),
        .tx    (uart_tx),
        .busy  (tx_busy)
    );

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            done_d          <= 1'b0;
            pending         <= 1'b0;
            state           <= IDLE;
            char_index      <= 7'd0;
            latched_decision<= 1'b0;
            latched_reason  <= 3'd0;
            latched_max     <= 8'd0;
            latched_sum     <= 32'd0;
            latched_active  <= 32'd0;
            latched_count   <= 8'd0;
            tx_start        <= 1'b0;
            tx_data         <= 8'd0;
        end
        else begin
            done_d   <= adas_done;
            tx_start <= 1'b0;

            if (adas_done && !done_d) begin
                pending          <= 1'b1;
                char_index       <= 7'd0;
                latched_decision <= adas_decision;
                latched_reason   <= adas_reason;
                latched_max      <= adas_global_max;
                latched_sum      <= adas_activation_sum;
                latched_active   <= adas_active_count;
                latched_count    <= output_count;
            end

            case (state)
                IDLE: begin
                    if (pending && !tx_busy) begin
                        tx_data  <= report_char(char_index);
                        tx_start <= 1'b1;
                        state    <= WAIT_BUSY;
                    end
                end

                WAIT_BUSY: begin
                    if (tx_busy)
                        state <= WAIT_DONE;
                end

                WAIT_DONE: begin
                    if (!tx_busy) begin
                        if (char_index == REPORT_LENGTH-1) begin
                            pending <= 1'b0;
                            state   <= IDLE;
                        end
                        else begin
                            char_index <= char_index + 1'b1;
                            state      <= IDLE;
                        end
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
