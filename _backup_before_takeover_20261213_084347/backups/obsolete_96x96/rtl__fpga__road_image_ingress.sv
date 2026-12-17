`timescale 1ns / 1ps

// USB-UART serial ingress for one fixed-size 96x96 grayscale road frame.
module road_image_ingress #(
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer BAUD_RATE = 115_200,
    parameter integer FRAME_BYTES = 9216
)(
    input  logic        clk,
    input  logic        resetn,
    input  logic        uart_rx,
    output logic        pixel_write,
    output logic [13:0] pixel_addr,
    output logic [7:0]  pixel_data,
    output logic [15:0] frame_sequence,
    output logic        frame_done,
    output logic        packet_error
);
    localparam integer CLOCKS_PER_BIT = CLK_FREQ_HZ / BAUD_RATE;
    logic [7:0] rx_data;
    logic rx_valid;
    logic framing_error;
    logic parser_error;

    assign packet_error = parser_error | framing_error;

    uart_rx_byte #(.CLOCKS_PER_BIT(CLOCKS_PER_BIT)) uart_receiver (
        .clk(clk), .resetn(resetn), .uart_rx(uart_rx),
        .data(rx_data), .valid(rx_valid), .framing_error(framing_error)
    );

    road_frame_parser #(.FRAME_BYTES(FRAME_BYTES), .ADDR_WIDTH(14)) frame_parser (
        .clk(clk), .resetn(resetn), .rx_data(rx_data), .rx_valid(rx_valid),
        .pixel_write(pixel_write), .pixel_addr(pixel_addr), .pixel_data(pixel_data),
        .frame_sequence(frame_sequence), .frame_done(frame_done), .packet_error(parser_error)
    );
endmodule
