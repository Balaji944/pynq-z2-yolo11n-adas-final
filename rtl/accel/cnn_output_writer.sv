`timescale 1ns / 1ps

module cnn_output_writer #(
    parameter integer CHANNELS = 16
)(
    input logic clk,
    input logic resetn,

    // Control
    input logic        start,
    input logic [31:0] base_addr,
    input logic [31:0] vector_count,

    output logic busy,
    output logic done,
    output logic error,

    // CNN output vector
    input logic [127:0] data_valid_vector,
    input logic         data_valid,
    output logic        data_ready,

    // Memory write master
    output logic        mem_wr_valid,
    output logic [31:0] mem_wr_addr,
    output logic [31:0] mem_wr_data,
    output logic [3:0]  mem_wr_strb,
    input logic         mem_wr_ready
);

    localparam S_IDLE  = 3'd0;
    localparam S_WAIT  = 3'd1;
    localparam S_WRITE = 3'd2;

    logic [2:0] state;

    logic [127:0] current_vector;
    logic [31:0] vectors_written;
    logic [1:0] word_index;
    logic [31:0] current_addr;

    always_comb begin
        mem_wr_valid = 1'b0;
        mem_wr_addr  = current_addr;
        mem_wr_data  = 32'd0;
        mem_wr_strb  = 4'b1111;

        if (state == S_WRITE) begin
            mem_wr_valid = 1'b1;
            case (word_index)
                2'd0: mem_wr_data = current_vector[31:0];
                2'd1: mem_wr_data = current_vector[63:32];
                2'd2: mem_wr_data = current_vector[95:64];
                2'd3: mem_wr_data = current_vector[127:96];
                default: mem_wr_data = 32'd0;
            endcase
        end
    end

    assign data_ready = (state == S_WAIT);

    always_ff @(posedge clk) begin
        if (!resetn) begin
            state <= S_IDLE;
            current_vector <= 128'd0;
            vectors_written <= 32'd0;
            word_index <= 2'd0;
            current_addr <= 32'd0;
            busy <= 1'b0;
            done <= 1'b0;
            error <= 1'b0;
        end else begin
            done <= 1'b0;

            case (state)
                S_IDLE: begin
                    busy <= 1'b0;
                    if (start) begin
                        $display("[WRITER] START received at time %0t", $time);
                        if (vector_count == 0) begin
                            error <= 1'b1;
                            state <= S_IDLE;
                        end else begin
                            error <= 1'b0;
                            current_addr <= base_addr;
                            vectors_written <= 32'd0;
                            word_index <= 2'd0;
                            busy <= 1'b1;
                            state <= S_WAIT;
                        end
                    end
                end

                S_WAIT: begin
                    busy <= 1'b1;
                    if (data_valid && data_ready) begin
                        current_vector <= data_valid_vector;
                        word_index <= 2'd0;
                        state <= S_WRITE;
                    end
                end

                S_WRITE: begin
                    busy <= 1'b1;
                    if (mem_wr_valid && mem_wr_ready) begin
                        if (word_index == 2'd3) begin
                            vectors_written <= vectors_written + 32'd1;
                            if (vectors_written + 32'd1 >= vector_count) begin
                                busy <= 1'b0;
                                done <= 1'b1;
                                state <= S_IDLE;
                            end else begin
                                current_addr <= current_addr + 32'd4;
                                word_index <= 2'd0;
                                state <= S_WAIT;
                            end
                        end else begin
                            word_index <= word_index + 2'd1;
                            current_addr <= current_addr + 32'd4;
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
