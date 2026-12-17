module simple_bus_interconnect (
    // CPU master interface
    input  logic        cpu_valid,
    input  logic        cpu_write,
    input  logic [31:0] cpu_addr,
    input  logic [31:0] cpu_wdata,
    input  logic [3:0]  cpu_wstrb,
    output logic [31:0] cpu_rdata,
    output logic        cpu_ready,

    // RAM interface
    output logic        ram_valid,
    output logic        ram_write,
    output logic [31:0] ram_addr,
    output logic [31:0] ram_wdata,
    output logic [3:0]  ram_wstrb,
    input  logic [31:0] ram_rdata,
    input  logic        ram_ready,

    // CNN interface
    output logic        cnn_valid,
    output logic        cnn_write,
    output logic [7:0]  cnn_addr,
    output logic [31:0] cnn_wdata,
    output logic [3:0]  cnn_wstrb,
    input  logic [31:0] cnn_rdata,
    input  logic        cnn_ready,

    // DMA interface
    output logic        dma_valid,
    output logic        dma_write,
    output logic [7:0]  dma_addr,
    output logic [31:0] dma_wdata,
    output logic [3:0]  dma_wstrb,
    input  logic [31:0] dma_rdata,
    input  logic        dma_ready
);

    wire access_ram = (cpu_addr[31:16] == 16'h0000);
    wire access_cnn = (cpu_addr[31:8]  == 24'h100000);
    wire access_dma = (cpu_addr[31:8]  == 24'h200000);

    // RAM
    assign ram_valid = cpu_valid && access_ram;
    assign ram_write = cpu_valid && access_ram && cpu_write;
    assign ram_addr  = cpu_addr;
    assign ram_wdata = cpu_wdata;
    assign ram_wstrb = cpu_wstrb;

    // CNN
    assign cnn_valid = cpu_valid && access_cnn;
    assign cnn_write = cpu_valid && access_cnn && cpu_write;
    assign cnn_addr  = cpu_addr[7:0];
    assign cnn_wdata = cpu_wdata;
    assign cnn_wstrb = cpu_wstrb;

    // DMA
    assign dma_valid = cpu_valid && access_dma;
    assign dma_write = cpu_valid && access_dma && cpu_write;
    assign dma_addr  = cpu_addr[7:0];
    assign dma_wdata = cpu_wdata;
    assign dma_wstrb = cpu_wstrb;

    // CPU return path
    assign cpu_rdata =
        !cpu_valid   ? 32'h00000000 :
        access_ram   ? ram_rdata :
        access_cnn   ? cnn_rdata :
        access_dma   ? dma_rdata :
                       32'h00000000;

    assign cpu_ready =
        !cpu_valid   ? 1'b0 :
        access_ram   ? ram_ready :
        access_cnn   ? cnn_ready :
        access_dma   ? dma_ready :
                       1'b0;

endmodule
