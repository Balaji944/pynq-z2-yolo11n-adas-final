`timescale 1ns / 1ps

module memory_arbiter (

    // ========================================================
    // CPU memory master
    // ========================================================

    input  logic        cpu_valid,
    input  logic        cpu_write,
    input  logic [31:0] cpu_addr,
    input  logic [31:0] cpu_wdata,
    input  logic [3:0]  cpu_wstrb,

    output logic [31:0] cpu_rdata,
    output logic        cpu_ready,

    // ========================================================
    // DMA read master
    // ========================================================

    input  logic        dma_rd_valid,
    input logic [31:0]  dma_rd_addr,

    output logic        dma_rd_ready,
    output logic [31:0] dma_rd_data,

    // ========================================================
    // DMA write master
    // ========================================================

    input  logic        dma_wr_valid,
    input logic [31:0]  dma_wr_addr,
    input logic [31:0]  dma_wr_data,
    input logic [3:0]   dma_wr_strb,

    output logic        dma_wr_ready,

    // ========================================================
    // CNN input-memory reader
    // ========================================================

    input  logic        cnn_rd_valid,
    input logic [31:0]  cnn_rd_addr,

    output logic        cnn_rd_ready,
    output logic [31:0] cnn_rd_data,

    // ========================================================
    // CNN output-memory writer
    // ========================================================

    input  logic        cnn_wr_valid,
    input logic [31:0]  cnn_wr_addr,
    input logic [31:0]  cnn_wr_data,
    input logic [3:0]   cnn_wr_strb,

    output logic        cnn_wr_ready,

    // ========================================================
    // Shared memory slave
    // ========================================================

    output logic        mem_valid,
    output logic        mem_write,
    output logic [31:0] mem_addr,
    output logic [31:0] mem_wdata,
    output logic [3:0]  mem_wstrb,

    input logic [31:0]  mem_rdata,
    input logic         mem_ready
);

    // ========================================================
    // Arbitration grants
    //
    // Priority:
    // CPU > CNN read > CNN write > DMA read > DMA write
    // ========================================================

    wire grant_cpu =
        cpu_valid;

    wire grant_cnn_rd =
        !cpu_valid &&
        cnn_rd_valid;

    wire grant_cnn_wr =
        !cpu_valid &&
        !cnn_rd_valid &&
        cnn_wr_valid;

    wire grant_dma_rd =
        !cpu_valid &&
        !cnn_rd_valid &&
        !cnn_wr_valid &&
        dma_rd_valid;

    wire grant_dma_wr =
        !cpu_valid &&
        !cnn_rd_valid &&
        !cnn_wr_valid &&
        !dma_rd_valid &&
        dma_wr_valid;

    // ========================================================
    // Shared memory request
    // ========================================================

    assign mem_valid =
        grant_cpu    ||
        grant_cnn_rd ||
        grant_cnn_wr ||
        grant_dma_rd ||
        grant_dma_wr;

    assign mem_write =
        grant_cpu    ? cpu_write :
        grant_cnn_wr ? 1'b1      :
        grant_dma_wr ? 1'b1      :
                       1'b0;

    assign mem_addr =
        grant_cpu    ? cpu_addr    :
        grant_cnn_rd ? cnn_rd_addr :
        grant_cnn_wr ? cnn_wr_addr :
        grant_dma_rd ? dma_rd_addr :
        grant_dma_wr ? dma_wr_addr :
                       32'h00000000;

    assign mem_wdata =
        grant_cpu    ? cpu_wdata    :
        grant_cnn_wr ? cnn_wr_data  :
        grant_dma_wr ? dma_wr_data  :
                       32'h00000000;

    assign mem_wstrb =
        grant_cpu    ? cpu_wstrb   :
        grant_cnn_wr ? cnn_wr_strb :
        grant_dma_wr ? dma_wr_strb :
                       4'b0000;

    // ========================================================
    // CPU response
    // ========================================================

    assign cpu_rdata = mem_rdata;

    assign cpu_ready =
        grant_cpu ? mem_ready : 1'b0;

    // ========================================================
    // CNN read response
    // ========================================================

    assign cnn_rd_data = mem_rdata;

    assign cnn_rd_ready =
        grant_cnn_rd ? mem_ready : 1'b0;

    // ========================================================
    // CNN write response
    // ========================================================

    assign cnn_wr_ready =
        grant_cnn_wr ? mem_ready : 1'b0;

    // ========================================================
    // DMA read response
    // ========================================================

    assign dma_rd_data = mem_rdata;

    assign dma_rd_ready =
        grant_dma_rd ? mem_ready : 1'b0;

    // ========================================================
    // DMA write response
    // ========================================================

    assign dma_wr_ready =
        grant_dma_wr ? mem_ready : 1'b0;

endmodule
