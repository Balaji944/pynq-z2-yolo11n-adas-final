`timescale 1ns / 1ps

// Receives TIL1 packets and writes each grayscale 160x160 tile to a selected
// ping-pong frame bank. CRC-16/CCITT-FALSE covers header fields and pixels.
module vehicle_tile_ingress #(
    parameter integer TILE_PIXELS = 25_600,
    parameter integer CLOCKS_PER_BIT = 33
)(
    input  logic clk,
    input  logic resetn,
    input  logic uart_rx,
    input  logic write_bank,
    output logic pixel_we,
    output logic pixel_bank,
    output logic [14:0] pixel_addr,
    output logic [7:0] pixel_data,
    output logic [15:0] frame_sequence,
    output logic [15:0] image_width,
    output logic [15:0] image_height,
    output logic [15:0] tile_index,
    output logic [15:0] tile_count,
    output logic [15:0] tile_x,
    output logic [15:0] tile_y,
    output logic packet_start,
    output logic tile_valid,
    output logic packet_error
);
    localparam logic [2:0] SYNC=0, HEADER=1, PIXELS=2, CRC_LO=3, CRC_HI=4;
    logic [2:0] state;
    logic [7:0] rx_data;
    logic rx_valid, framing_error;
    logic [1:0] magic_index;
    logic [3:0] header_index;
    logic [14:0] pixel_count;
    logic [15:0] crc, received_crc;
    logic [15:0] seq_q, width_q, height_q, index_q, count_q, x_q, y_q;

    uart_rx_byte #(.CLOCKS_PER_BIT(CLOCKS_PER_BIT)) receiver (
        .clk(clk), .resetn(resetn), .uart_rx(uart_rx),
        .data(rx_data), .valid(rx_valid), .framing_error(framing_error)
    );

    function automatic logic [15:0] crc16_byte(input logic [15:0] c_in, input logic [7:0] value);
        logic [15:0] c;
        integer j;
        begin
            c = c_in ^ {value, 8'h00};
            for (j=0; j<8; j=j+1) c = c[15] ? ((c<<1)^16'h1021) : (c<<1);
            crc16_byte = c;
        end
    endfunction

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state <= SYNC; magic_index <= 0; header_index <= 0; pixel_count <= 0;
            crc <= 16'hFFFF; received_crc <= 0;
            seq_q <= 0; width_q <= 0; height_q <= 0; index_q <= 0;
            count_q <= 0; x_q <= 0; y_q <= 0;
            pixel_we <= 0; pixel_bank <= 0; pixel_addr <= 0; pixel_data <= 0;
            frame_sequence <= 0; image_width <= 0; image_height <= 0;
            tile_index <= 0; tile_count <= 0; tile_x <= 0; tile_y <= 0;
            packet_start <= 0; tile_valid <= 0; packet_error <= 0;
        end else begin
            pixel_we <= 0;
            packet_start <= 0;
            tile_valid <= 0;
            packet_error <= 0;
            if (framing_error) begin state <= SYNC; magic_index <= 0; packet_error <= 1; end
            if (rx_valid) begin
                case (state)
                    SYNC: begin
                        case (magic_index)
                            0: magic_index <= (rx_data==8'h54) ? 1 : 0;
                            1: if(rx_data==8'h49) magic_index<=2; else magic_index<=(rx_data==8'h54)?1:0;
                            2: if(rx_data==8'h4C) magic_index<=3; else magic_index<=(rx_data==8'h54)?1:0;
                            default: begin
                                if(rx_data==8'h31) begin
                                    state<=HEADER; header_index<=0; crc<=16'hFFFF;
                                    pixel_count<=0; received_crc<=0; pixel_bank<=write_bank;
                                    packet_start<=1;
                                end
                                magic_index<=(rx_data==8'h54)?1:0;
                            end
                        endcase
                    end
                    HEADER: begin
                        crc <= crc16_byte(crc,rx_data);
                        case(header_index)
                            0:seq_q[7:0]<=rx_data; 1:seq_q[15:8]<=rx_data;
                            2:width_q[7:0]<=rx_data; 3:width_q[15:8]<=rx_data;
                            4:height_q[7:0]<=rx_data; 5:height_q[15:8]<=rx_data;
                            6:index_q[7:0]<=rx_data; 7:index_q[15:8]<=rx_data;
                            8:count_q[7:0]<=rx_data; 9:count_q[15:8]<=rx_data;
                            10:x_q[7:0]<=rx_data; 11:x_q[15:8]<=rx_data;
                            12:y_q[7:0]<=rx_data; 13:y_q[15:8]<=rx_data;
                            default: ;
                        endcase
                        if(header_index==13) state<=PIXELS;
                        header_index<=header_index+1'b1;
                    end
                    PIXELS: begin
                        pixel_we<=1; pixel_addr<=pixel_count; pixel_data<=rx_data;
                        crc<=crc16_byte(crc,rx_data);
                        if(pixel_count==TILE_PIXELS-1) state<=CRC_LO;
                        pixel_count<=pixel_count+1'b1;
                    end
                    CRC_LO: begin received_crc[7:0]<=rx_data; state<=CRC_HI; end
                    CRC_HI: begin
                        if(({rx_data,received_crc[7:0]}==crc) && width_q>=160 && height_q>=160 && count_q!=0) begin
                            frame_sequence<=seq_q; image_width<=width_q; image_height<=height_q;
                            tile_index<=index_q; tile_count<=count_q; tile_x<=x_q; tile_y<=y_q;
                            tile_valid<=1;
                        end else packet_error<=1;
                        state<=SYNC; magic_index<=0;
                    end
                    default: begin state<=SYNC; magic_index<=0; end
                endcase
            end
        end
    end
endmodule
