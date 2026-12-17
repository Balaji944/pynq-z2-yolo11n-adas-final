`timescale 1ns / 1ps

// ============================================================
// Feature Vector FIFO
//
// Stores:
//
//   512-bit = 16 × INT32 feature vector
//   6-bit row coordinate
//   6-bit column coordinate
//
// Used to decouple the convolution engine from the
// ReLU / serialization / pooling path.
//
// ============================================================

module feature_vector_fifo #(
    parameter integer DEPTH = 4
)(
    input logic clk,
    input logic resetn,

    // --------------------------------------------------------
    // Input
    // --------------------------------------------------------

    input logic [511:0] in_data,
    input logic [5:0]   in_row,
    input logic [5:0]   in_col,

    input logic         in_valid,
    output logic        in_ready,

    // --------------------------------------------------------
    // Output
    // --------------------------------------------------------

    output logic [511:0] out_data,
    output logic [5:0]   out_row,
    output logic [5:0]   out_col,

    output logic         out_valid,
    input logic          out_ready,

    // --------------------------------------------------------
    // Status
    // --------------------------------------------------------

    output logic [$clog2(DEPTH+1)-1:0] count
);

    // --------------------------------------------------------
    // Pointer width
    // --------------------------------------------------------

    localparam integer PTR_W =
        (DEPTH <= 2) ? 1 : $clog2(DEPTH);

    logic [PTR_W-1:0] write_ptr;
    logic [PTR_W-1:0] read_ptr;

    // --------------------------------------------------------
    // FIFO memories
    //
    // 512-bit feature vector
    // 6-bit row
    // 6-bit column
    //
    // Do not force BRAM for the baseline run. DEPTH=4 is very
    // small, and Vivado is free to choose the appropriate
    // memory implementation.
    // --------------------------------------------------------

    logic [5:0]   row_mem  [0:DEPTH-1];
    logic [5:0]   col_mem  [0:DEPTH-1];
    logic [511:0] data_mem [0:DEPTH-1];

    // --------------------------------------------------------
    // FIFO operations
    // --------------------------------------------------------

    wire do_write = in_valid && in_ready;
    wire do_read  = out_valid && out_ready;

    // --------------------------------------------------------
    // Handshake
    // --------------------------------------------------------

    assign in_ready  = (count < DEPTH);
    assign out_valid = (count != 0);

    // --------------------------------------------------------
    // Head of FIFO
    // --------------------------------------------------------

    always_comb begin
        out_data = data_mem[read_ptr];
        out_row  = row_mem[read_ptr];
        out_col  = col_mem[read_ptr];
    end

    // --------------------------------------------------------
    // FIFO storage and pointers
    // --------------------------------------------------------

    always_ff @(posedge clk) begin

        if (!resetn) begin

            write_ptr <= '0;
            read_ptr  <= '0;
            count     <= '0;

        end
        else begin

            // ------------------------------------------------
            // Write
            // ------------------------------------------------

            if (do_write) begin

                data_mem[write_ptr] <= in_data;
                row_mem[write_ptr]  <= in_row;
                col_mem[write_ptr]  <= in_col;

                if (write_ptr == DEPTH-1)
                    write_ptr <= '0;
                else
                    write_ptr <= write_ptr + 1'b1;

            end

            // ------------------------------------------------
            // Read
            // ------------------------------------------------

            if (do_read) begin

                if (read_ptr == DEPTH-1)
                    read_ptr <= '0;
                else
                    read_ptr <= read_ptr + 1'b1;

            end

            // ------------------------------------------------
            // Count update
            // ------------------------------------------------

            case ({do_write, do_read})

                2'b10:
                    count <= count + 1'b1;

                2'b01:
                    count <= count - 1'b1;

                default:
                    count <= count;

            endcase

        end

    end

endmodule
