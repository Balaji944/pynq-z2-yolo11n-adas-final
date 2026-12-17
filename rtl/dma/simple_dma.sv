`timescale 1ns / 1ps

module simple_dma #(
    parameter integer ADDR_WIDTH = 32
)(
    input logic clk,
    input logic resetn,

    // ========================================================
    // Control
    // ========================================================

    input logic        start,
    input logic [31:0] src_addr,
    input logic [31:0] dst_addr,
    input logic [31:0] length_words,

    output logic        busy,
    output logic        done,
    output logic        error,

    // ========================================================
    // DMA read master
    //
    // Read request is issued in S_READ.
    // Data is captured in S_READ_WAIT on the following cycle.
    // ========================================================

    output logic        rd_valid,
    output logic [31:0] rd_addr,

    input logic         rd_ready,
    input logic [31:0]  rd_data,

    // ========================================================
    // DMA write master
    // ========================================================

    output logic        wr_valid,
    output logic [31:0] wr_addr,
    output logic [31:0] wr_data,
    output logic [3:0]  wr_strb,

    input logic         wr_ready
);

    // ========================================================
    // State machine
    // ========================================================

    localparam S_IDLE      = 3'd0;
    localparam S_READ      = 3'd1;
    localparam S_READ_WAIT = 3'd2;
    localparam S_WRITE     = 3'd3;

    logic [2:0] state;

    // ========================================================
    // Transfer registers
    // ========================================================

    logic [31:0] current_src;
    logic [31:0] current_dst;
    logic [31:0] remaining;

    logic [31:0] read_data_reg;

    // ========================================================
    // Output logic
    // ========================================================

    always_comb begin

        rd_valid = 1'b0;
        rd_addr  = current_src;

        wr_valid = 1'b0;
        wr_addr  = current_dst;
        wr_data  = read_data_reg;
        wr_strb  = 4'b1111;

        case (state)

            S_READ: begin

                rd_valid = 1'b1;

            end

            S_WRITE: begin

                wr_valid = 1'b1;

            end

            default: begin

            end

        endcase

    end

    // ========================================================
    // Sequential controller
    // ========================================================

    always_ff @(posedge clk) begin

        if (!resetn) begin

            state <= S_IDLE;

            current_src <= 32'd0;
            current_dst <= 32'd0;
            remaining   <= 32'd0;

            read_data_reg <= 32'd0;

            busy  <= 1'b0;
            done  <= 1'b0;
            error <= 1'b0;

        end
        else begin

            // DONE is a pulse.

            done <= 1'b0;

            case (state)

                // =================================================
                // IDLE
                // =================================================

                S_IDLE: begin

                    busy <= 1'b0;

                    if (start) begin

                        if (length_words == 0) begin

                            error <= 1'b1;
                            busy  <= 1'b0;

                        end
                        else begin

                            error <= 1'b0;

                            current_src <= src_addr;
                            current_dst <= dst_addr;

                            remaining <= length_words;

                            busy <= 1'b1;

                            state <= S_READ;

                        end

                    end

                end

                // =================================================
                // ISSUE READ
                // =================================================

                S_READ: begin

                    busy <= 1'b1;

                    if (rd_valid && rd_ready) begin

                        // The request has been accepted.
                        //
                        // The memory is allowed one clock to
                        // produce rd_data.

                        state <= S_READ_WAIT;

                    end

                end

                // =================================================
                // WAIT FOR REGISTERED RAM READ DATA
                // =================================================

                S_READ_WAIT: begin

                    busy <= 1'b1;

                    // Capture the data returned by the memory.

                    read_data_reg <= rd_data;

                    state <= S_WRITE;

                end

                // =================================================
                // WRITE
                // =================================================

                S_WRITE: begin

                    busy <= 1'b1;

                    if (wr_valid && wr_ready) begin

                        if (remaining == 32'd1) begin

                            remaining <= 32'd0;

                            busy <= 1'b0;

                            done <= 1'b1;

                            state <= S_IDLE;

                        end
                        else begin

                            remaining <= remaining - 32'd1;

                            current_src <=
                                current_src + 32'd4;

                            current_dst <=
                                current_dst + 32'd4;

                            state <= S_READ;

                        end

                    end

                end

                default: begin

                    state <= S_IDLE;

                    busy <= 1'b0;

                    done <= 1'b0;

                    error <= 1'b1;

                end

            endcase

        end

    end

endmodule
