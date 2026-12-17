`timescale 1ns / 1ps

// Parses IMG1 + sequence[15:0] + FRAME_BYTES pixels + CRC16/CCITT-FALSE.
// CRC covers payload bytes only. Pixel writes are provisional until frame_done.
module road_frame_parser #(
    parameter integer FRAME_BYTES = 9216,
    parameter integer ADDR_WIDTH = 14
)(
    input  logic                  clk,
    input  logic                  resetn,
    input  logic [7:0]            rx_data,
    input  logic                  rx_valid,
    output logic                  pixel_write,
    output logic [ADDR_WIDTH-1:0] pixel_addr,
    output logic [7:0]            pixel_data,
    output logic [15:0]           frame_sequence,
    output logic                  frame_done,
    output logic                  packet_error
);
    localparam integer COUNT_W = (FRAME_BYTES < 2) ? 1 : $clog2(FRAME_BYTES);
    typedef enum logic [3:0] {MAGIC_I, MAGIC_M, MAGIC_G, MAGIC_1, SEQ_LO, SEQ_HI,
                              PAYLOAD, CRC_LO, CRC_HI} state_t;
    state_t state;
    logic [COUNT_W-1:0] payload_count;
    logic [15:0] crc;
    logic [7:0] received_crc_lo;

    function automatic logic [15:0] crc16_byte(input logic [15:0] crc_in, input logic [7:0] value);
        logic [15:0] c;
        integer bit_number;
        begin
            c = crc_in ^ {value, 8'h00};
            for (bit_number = 0; bit_number < 8; bit_number = bit_number + 1)
                c = c[15] ? ((c << 1) ^ 16'h1021) : (c << 1);
            crc16_byte = c;
        end
    endfunction

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state         <= MAGIC_I;
            payload_count <= '0;
            crc           <= 16'hFFFF;
            received_crc_lo <= 8'd0;
            frame_sequence <= 16'd0;
            pixel_write   <= 1'b0;
            pixel_addr    <= '0;
            pixel_data    <= 8'd0;
            frame_done    <= 1'b0;
            packet_error  <= 1'b0;
        end else begin
            pixel_write  <= 1'b0;
            frame_done   <= 1'b0;
            packet_error <= 1'b0;
            if (rx_valid) begin
                case (state)
                    MAGIC_I: if (rx_data == 8'h49) state <= MAGIC_M;
                    MAGIC_M: begin
                        if (rx_data == 8'h4D) state <= MAGIC_G;
                        else if (rx_data == 8'h49) state <= MAGIC_M;
                        else state <= MAGIC_I;
                    end
                    MAGIC_G: if (rx_data == 8'h47) state <= MAGIC_1; else state <= MAGIC_I;
                    MAGIC_1: if (rx_data == 8'h31) state <= SEQ_LO; else state <= MAGIC_I;
                    SEQ_LO: begin
                        frame_sequence[7:0] <= rx_data;
                        state <= SEQ_HI;
                    end
                    SEQ_HI: begin
                        frame_sequence[15:8] <= rx_data;
                        payload_count <= '0;
                        crc <= 16'hFFFF;
                        state <= PAYLOAD;
                    end
                    PAYLOAD: begin
                        pixel_write <= 1'b1;
                        pixel_addr <= payload_count;
                        pixel_data <= rx_data;
                        crc <= crc16_byte(crc, rx_data);
                        if (payload_count == FRAME_BYTES - 1) state <= CRC_LO;
                        else payload_count <= payload_count + 1'b1;
                    end
                    CRC_LO: begin
                        received_crc_lo <= rx_data;
                        state <= CRC_HI;
                    end
                    CRC_HI: begin
                        if ({rx_data, received_crc_lo} == crc) frame_done <= 1'b1;
                        else packet_error <= 1'b1;
                        state <= MAGIC_I;
                    end
                    default: state <= MAGIC_I;
                endcase
            end
        end
    end
endmodule
