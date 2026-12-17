`timescale 1ns / 1ps

module uart_rx_byte_tb;
    localparam integer CPB = 8;
    logic clk = 0;
    logic resetn = 0;
    logic uart_rx = 1;
    logic [7:0] data;
    logic valid;
    logic framing_error;
    integer received = 0;

    always #5 clk = ~clk;

    uart_rx_byte #(.CLOCKS_PER_BIT(CPB)) dut (
        .clk(clk), .resetn(resetn), .uart_rx(uart_rx),
        .data(data), .valid(valid), .framing_error(framing_error)
    );

    always @(posedge clk) begin
        if (valid) begin
            if (data !== 8'hA6) $fatal(1, "UART byte mismatch: %02X", data);
            received <= received + 1;
        end
        if (framing_error) $fatal(1, "Unexpected framing error");
    end

    task automatic send_bit(input logic value);
        begin
            uart_rx = value;
            repeat (CPB) @(posedge clk);
        end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        resetn = 1;
        repeat (4) @(posedge clk);
        send_bit(1'b0);
        send_bit(1'b0); // bit 0
        send_bit(1'b1); // bit 1
        send_bit(1'b1); // bit 2
        send_bit(1'b0); // bit 3
        send_bit(1'b0); // bit 4
        send_bit(1'b1); // bit 5
        send_bit(1'b0); // bit 6
        send_bit(1'b1); // bit 7
        send_bit(1'b1); // stop
        repeat (4) @(posedge clk);
        if (received != 1) $fatal(1, "Expected one received byte, got %0d", received);
        $display("UART RX BYTE TEST PASSED");
        $finish;
    end
endmodule
