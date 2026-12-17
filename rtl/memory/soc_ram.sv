`timescale 1ns / 1ps

module soc_ram #(
    parameter integer WORDS = 4096,
    parameter INIT_FILE = ""
)(
    input logic clk,
    input logic resetn,

    input logic        valid,
    input logic        write,
    input logic [31:0] addr,
    input logic [31:0] wdata,
    input logic [3:0]  wstrb,

    output logic [31:0] rdata,
    output logic        ready
);

    // ========================================================
    // 4096 x 32-bit data RAM
    //
    // Block-RAM friendly:
    // - No reset loop over the whole memory
    // - Synchronous read
    // - Byte write enables
    // ========================================================

    (* ram_style = "block" *)
    logic [31:0] mem [0:WORDS-1];

    // Optional FPGA power-up contents. Leave INIT_FILE empty for
    // simulations that initialize RAM hierarchically in their testbench.
    // Vivado can map this initialization into the inferred block RAM.
    initial begin
        if (INIT_FILE != "") begin
            $readmemh(INIT_FILE, mem);
        end
    end

    // 4096 words = 12 address bits.
    wire [11:0] word_addr = addr[13:2];

    logic read_pending;

    // A write completes on its accepting edge. A synchronous read is
    // captured first, then acknowledged during the following cycle so
    // the requester samples the NEW rdata value, not the previous word.
    assign ready = valid && (write || read_pending);

    always_ff @(posedge clk) begin
        if (!resetn) begin
            rdata        <= 32'd0;
            read_pending <= 1'b0;
        end
        else if (!valid) begin
            read_pending <= 1'b0;
        end
        else if (write) begin
            read_pending <= 1'b0;
            if (wstrb[0]) mem[word_addr][7:0]   <= wdata[7:0];
            if (wstrb[1]) mem[word_addr][15:8]  <= wdata[15:8];
            if (wstrb[2]) mem[word_addr][23:16] <= wdata[23:16];
            if (wstrb[3]) mem[word_addr][31:24] <= wdata[31:24];
        end
        else if (!read_pending) begin
            rdata        <= mem[word_addr];
            read_pending <= 1'b1;
        end
        else begin
            // The requester observes ready=1 and consumes rdata on this
            // edge. Drop the pending flag for the next bus transaction.
            read_pending <= 1'b0;
        end
    end

endmodule
