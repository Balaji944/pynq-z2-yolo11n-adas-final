`timescale 1ns / 1ps

module cnn_memory_stream (

    input logic clk,
    input logic resetn,

    // ========================================================
    // Control
    // ========================================================

    input logic        start,
    input logic [31:0] source_addr,
    input logic [15:0] width,
    input logic [15:0] height,

    output logic busy,
    output logic done,
    output logic error,

    // ========================================================
    // Synchronous memory read interface
    //
    // Request accepted:
    //     cycle N
    //
    // Data available:
    //     cycle N+1
    // ========================================================

    output logic        mem_rd_valid,
    output logic [31:0] mem_rd_addr,

    input logic         mem_rd_ready,
    input logic [31:0]  mem_rd_data,

    // ========================================================
    // INT8 pixel stream
    // ========================================================

    output logic              pixel_valid,
    input  logic              pixel_ready,
    output logic signed [7:0] pixel
);

    // ========================================================
    // States
    // ========================================================

    localparam S_IDLE      = 3'd0;
    localparam S_READ      = 3'd1;
    localparam S_READ_WAIT = 3'd2;
    localparam S_STREAM    = 3'd3;

    logic [2:0] state;

    // ========================================================
    // Configuration
    // ========================================================

    logic [31:0] current_addr;
    logic [31:0] total_words;
    logic [31:0] remaining_words;

    // ========================================================
    // Current memory word
    // ========================================================

    logic [31:0] read_word;

    // ========================================================
    // Byte position
    //
    // 0 -> [7:0]
    // 1 -> [15:8]
    // 2 -> [23:16]
    // 3 -> [31:24]
    // ========================================================

    logic [1:0] byte_index;

    // ========================================================
    // Memory read request
    // ========================================================

    always_comb begin

        mem_rd_valid = 1'b0;
        mem_rd_addr  = current_addr;

        if (state == S_READ)
            mem_rd_valid = 1'b1;

    end

    // ========================================================
    // Pixel output
    // ========================================================

    always_comb begin

        pixel_valid = 1'b0;
        pixel       = 8'sd0;

        if (state == S_STREAM) begin

            pixel_valid = 1'b1;

            case (byte_index)

                2'd0:
                    pixel = $signed(read_word[7:0]);

                2'd1:
                    pixel = $signed(read_word[15:8]);

                2'd2:
                    pixel = $signed(read_word[23:16]);

                2'd3:
                    pixel = $signed(read_word[31:24]);

                default:
                    pixel = 8'sd0;

            endcase

        end

    end

    // ========================================================
    // Sequential controller
    // ========================================================

    always_ff @(posedge clk) begin

        if (!resetn) begin

            state <= S_IDLE;

            current_addr   <= 32'd0;
            total_words    <= 32'd0;
            remaining_words <= 32'd0;

            read_word <= 32'd0;
            byte_index <= 2'd0;

            busy  <= 1'b0;
            done  <= 1'b0;
            error <= 1'b0;

        end
        else begin

            done <= 1'b0;

            case (state)

                // =================================================
                // IDLE
                // =================================================

                S_IDLE: begin

                    busy <= 1'b0;

                    if (start) begin

                        // A 0-sized frame is invalid.

                        if ((width == 0) || (height == 0)) begin

                            error <= 1'b1;

                            busy <= 1'b0;

                        end
                        else begin

                            error <= 1'b0;

                            current_addr <= source_addr;

                            // 4 pixels per 32-bit word.
                            //
                            // Round up in case total pixels
                            // isn't divisible by four.

                            total_words <=
                                ((width * height) + 3) >> 2;

                            remaining_words <=
                                ((width * height) + 3) >> 2;

                            byte_index <= 2'd0;

                            busy <= 1'b1;

                            state <= S_READ;

                        end

                    end

                end

                // =================================================
                // READ REQUEST
                // =================================================

                S_READ: begin

                    busy <= 1'b1;

                    if (mem_rd_valid && mem_rd_ready) begin

                        state <= S_READ_WAIT;

                    end

                end

                // =================================================
                // WAIT FOR SYNCHRONOUS MEMORY RESPONSE
                // =================================================

                S_READ_WAIT: begin

                    busy <= 1'b1;

                    read_word <= mem_rd_data;

                    byte_index <= 2'd0;

                    state <= S_STREAM;

                end

                // =================================================
                // STREAM FOUR PIXELS
                // =================================================

                S_STREAM: begin

                    busy <= 1'b1;

                    if (pixel_valid && pixel_ready) begin

                        if (byte_index == 2'd3) begin

                            // Four pixels consumed.

                            if (remaining_words == 32'd1) begin

                                remaining_words <= 32'd0;

                                busy <= 1'b0;

                                done <= 1'b1;

                                state <= S_IDLE;

                            end
                            else begin

                                remaining_words <=
                                    remaining_words - 32'd1;

                                current_addr <=
                                    current_addr + 32'd4;

                                state <= S_READ;

                            end

                        end
                        else begin

                            byte_index <=
                                byte_index + 2'd1;

                        end

                    end

                end

                default: begin

                    state <= S_IDLE;

                    busy <= 1'b0;

                    error <= 1'b1;

                end

            endcase

        end

    end

endmodule
