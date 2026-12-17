`timescale 1ns / 1ps

module dma_regs (

    input  logic        clk,
    input  logic        resetn,

    // CPU bus
    input  logic        valid,
    input  logic        write,
    input  logic [7:0]  addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,

    output logic [31:0] rdata,
    output logic        ready,

    // DMA status
    input  logic        dma_busy,
    input  logic        dma_done,
    input  logic        dma_error,

    // DMA control
    output logic        dma_start,
    output logic [31:0] source_addr,
    output logic [31:0] dest_addr,
    output logic [31:0] length_words
);

    localparam logic [7:0] REG_CONTROL     = 8'h00;
    localparam logic [7:0] REG_STATUS      = 8'h04;
    localparam logic [7:0] REG_SOURCE_ADDR = 8'h08;
    localparam logic [7:0] REG_DEST_ADDR   = 8'h0C;
    localparam logic [7:0] REG_LENGTH      = 8'h10;

    assign ready = valid;

    wire reg_write = valid && write && (|wstrb);

    always_ff @(posedge clk) begin

        if (!resetn) begin

            dma_start <= 1'b0;

            source_addr <= 32'd0;
            dest_addr <= 32'd0;
            length_words <= 32'd0;

        end
        else begin

            // START is a one-cycle pulse.
            dma_start <= 1'b0;

            if (reg_write) begin

                case (addr)

                    REG_CONTROL: begin

                        if (wstrb[0] && wdata[0])
                            dma_start <= 1'b1;

                    end

                    REG_SOURCE_ADDR: begin

                        if (wstrb[0])
                            source_addr[7:0] <= wdata[7:0];

                        if (wstrb[1])
                            source_addr[15:8] <= wdata[15:8];

                        if (wstrb[2])
                            source_addr[23:16] <= wdata[23:16];

                        if (wstrb[3])
                            source_addr[31:24] <= wdata[31:24];

                    end

                    REG_DEST_ADDR: begin

                        if (wstrb[0])
                            dest_addr[7:0] <= wdata[7:0];

                        if (wstrb[1])
                            dest_addr[15:8] <= wdata[15:8];

                        if (wstrb[2])
                            dest_addr[23:16] <= wdata[23:16];

                        if (wstrb[3])
                            dest_addr[31:24] <= wdata[31:24];

                    end

                    REG_LENGTH: begin

                        if (wstrb[0])
                            length_words[7:0] <= wdata[7:0];

                        if (wstrb[1])
                            length_words[15:8] <= wdata[15:8];

                        if (wstrb[2])
                            length_words[23:16] <= wdata[23:16];

                        if (wstrb[3])
                            length_words[31:24] <= wdata[31:24];

                    end

                    default: begin
                    end

                endcase

            end

        end

    end

    always_comb begin

        rdata = 32'd0;

        case (addr)

            REG_CONTROL:
                rdata[0] = dma_start;

            REG_STATUS: begin

                rdata[0] = dma_busy;
                rdata[1] = dma_done;
                rdata[2] = dma_error;

            end

            REG_SOURCE_ADDR:
                rdata = source_addr;

            REG_DEST_ADDR:
                rdata = dest_addr;

            REG_LENGTH:
                rdata = length_words;

            default:
                rdata = 32'd0;

        endcase

    end

endmodule
