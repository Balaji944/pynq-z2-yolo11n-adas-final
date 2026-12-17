`timescale 1ns / 1ps

module soc_top #(
    parameter RAM_INIT_FILE = ""
)(
    input logic clk,
    input logic resetn,

    // CPU debug
    output logic [31:0] debug_pc,
    output logic [31:0] debug_instruction,
    output logic [31:0] debug_x1,
    output logic [31:0] debug_x2,
    output logic [31:0] debug_x3,

    // Legacy CNN configuration/debug (unused by the custom-instruction datapath)
    output logic        cnn_accel_start,
    output logic [31:0] cnn_input_addr,
    output logic [31:0] cnn_weight_addr,
    output logic [31:0] cnn_output_addr,
    output logic [15:0] cnn_input_width,
    output logic [15:0] cnn_input_height,
    output logic [15:0] cnn_input_channels,
    output logic [15:0] cnn_output_channels,
    output logic [7:0]  cnn_kernel_size,
    output logic [7:0]  cnn_stride,
    output logic [31:0] cnn_output_count_debug,

    // ADAS status/telemetry for board-level LEDs, display and UART
    output logic        adas_done,
    output logic        adas_decision,
    output logic [2:0]  adas_reason,
    output logic [7:0]  adas_global_max,
    output logic [31:0] adas_activation_sum,
    output logic [31:0] adas_active_count
);
    assign cnn_input_addr = 0;
    assign cnn_weight_addr = 0;
    assign cnn_input_width = 0;
    assign cnn_input_height = 0;
    assign cnn_input_channels = 0;
    assign cnn_output_channels = 0;
    assign cnn_kernel_size = 0;
    assign cnn_stride = 0;

    // Bus Wires
    logic        imem_valid, imem_ready;
    logic [31:0] imem_addr, imem_rdata;
    logic        cpu_valid, cpu_write, cpu_ready;
    logic [31:0] cpu_addr, cpu_wdata, cpu_rdata;
    logic [3:0]  cpu_wstrb;
    logic        ram_valid, ram_write, ram_ready;
    logic [31:0] ram_addr, ram_wdata, ram_rdata;
    logic [3:0]  ram_wstrb;
    logic        dma_valid, dma_write, dma_ready;
    logic [7:0]  dma_addr;
    logic [31:0] dma_wdata, dma_rdata;
    logic [3:0]  dma_wstrb;

    // Custom CNN wires
    logic        custom_cmd_valid, custom_ready;
    logic [2:0]  custom_funct3;
    logic [31:0] custom_rs1_data, custom_rs2_data, custom_rd_data;

    // Memory Arbiters
    logic        cnn_wr_valid, cnn_wr_ready;
    logic [31:0] cnn_wr_addr, cnn_wr_data;
    logic [3:0]  cnn_wr_strb;
    logic        dma_rd_valid, dma_rd_ready, dma_wr_valid, dma_wr_ready, mem_valid, mem_write, mem_ready;
    logic [31:0] dma_rd_addr, dma_rd_data, dma_wr_addr, dma_wr_data, mem_addr, mem_wdata, mem_rdata;
    logic [3:0]  dma_wr_strb, mem_wstrb;

    // Firmware ROM
    logic [31:0] firmware_data;
    firmware_rom firmware_rom_inst (
        .addr (imem_addr[13:2]),
        .data (firmware_data)
    );
    always_comb begin
        imem_rdata = firmware_data;
        imem_ready = imem_valid;
    end

    // CPU
    rv32i_core cpu_inst (
        .clk               (clk),
        .resetn            (resetn),
        .imem_valid        (imem_valid),
        .imem_addr         (imem_addr),
        .imem_rdata        (imem_rdata),
        .imem_ready        (imem_ready),
        .dmem_valid        (cpu_valid),
        .dmem_write        (cpu_write),
        .dmem_addr         (cpu_addr),
        .dmem_wdata        (cpu_wdata),
        .dmem_wstrb        (cpu_wstrb),
        .dmem_rdata        (cpu_rdata),
        .dmem_ready        (cpu_ready),
        .debug_pc          (debug_pc),
        .debug_instruction (debug_instruction),
        .debug_x1          (debug_x1),
        .debug_x2          (debug_x2),
        .debug_x3          (debug_x3),
        .cnn_cmd_valid     (custom_cmd_valid),
        .cnn_funct3        (custom_funct3),
        .cnn_rs1_data      (custom_rs1_data),
        .cnn_rs2_data      (custom_rs2_data),
        .cnn_rd_data       (custom_rd_data),
        .cnn_ready         (custom_ready)
    );

    // CNN Wrapper (Direct Custom Instruction Connection)
    cnn_accel_wrapper cnn_wrapper_inst (
        .clk               (clk),
        .resetn            (resetn),
        .cnn_cmd_valid     (custom_cmd_valid),
        .cnn_funct3        (custom_funct3),
        .cnn_rs1_data      (custom_rs1_data),
        .cnn_rs2_data      (custom_rs2_data),
        .cnn_rd_data       (custom_rd_data),
        .cnn_ready         (custom_ready),
        .adas_max_threshold   (8'd200),
        .adas_sum_threshold   (32'd400000),
        .adas_active_threshold(32'd3000),
        .adas_enable_mask     (3'b111),
        .mem_wr_valid      (cnn_wr_valid),
        .mem_wr_addr       (cnn_wr_addr),
        .mem_wr_data       (cnn_wr_data),
        .mem_wr_strb       (cnn_wr_strb),
        .mem_wr_ready      (cnn_wr_ready),
        .cnn_start_event   (cnn_accel_start),
        .adas_done         (adas_done),
        .adas_decision     (adas_decision),
        .adas_reason       (adas_reason),
        .adas_global_max   (adas_global_max),
        .adas_activation_sum(adas_activation_sum),
        .adas_active_count (adas_active_count),
        .output_count_debug(cnn_output_count_debug),
        .output_addr_debug (cnn_output_addr)
    );

    // Interconnect
    simple_bus_interconnect bus_inst (
        .cpu_valid (cpu_valid), .cpu_write (cpu_write), .cpu_addr  (cpu_addr),
        .cpu_wdata (cpu_wdata), .cpu_wstrb (cpu_wstrb), .cpu_rdata (cpu_rdata), .cpu_ready (cpu_ready),
        .ram_valid (ram_valid), .ram_write (ram_write), .ram_addr  (ram_addr),
        .ram_wdata (ram_wdata), .ram_wstrb (ram_wstrb), .ram_rdata (ram_rdata), .ram_ready (ram_ready),
        .cnn_valid (), .cnn_write (), .cnn_addr  (), .cnn_wdata (), .cnn_wstrb (), .cnn_rdata (32'd0), .cnn_ready (1'b1),
        .dma_valid (dma_valid), .dma_write (dma_write), .dma_addr  (dma_addr),
        .dma_wdata (dma_wdata), .dma_wstrb (dma_wstrb), .dma_rdata (dma_rdata), .dma_ready (dma_ready)
    );

    memory_arbiter memory_arbiter_inst (
        .cpu_valid      (ram_valid), .cpu_write      (ram_write), .cpu_addr       (ram_addr),
        .cpu_wdata      (ram_wdata), .cpu_wstrb      (ram_wstrb), .cpu_rdata      (ram_rdata), .cpu_ready      (ram_ready),
        .dma_rd_valid   (dma_rd_valid), .dma_rd_addr    (dma_rd_addr), .dma_rd_ready   (dma_rd_ready), .dma_rd_data    (dma_rd_data),
        .dma_wr_valid   (dma_wr_valid), .dma_wr_addr    (dma_wr_addr), .dma_wr_data    (dma_wr_data), .dma_wr_strb    (dma_wr_strb), .dma_wr_ready   (dma_wr_ready),
        .cnn_rd_valid   (1'b0), .cnn_rd_addr    (32'd0), .cnn_rd_ready   (), .cnn_rd_data    (),
        .cnn_wr_valid   (cnn_wr_valid), .cnn_wr_addr    (cnn_wr_addr), .cnn_wr_data    (cnn_wr_data), .cnn_wr_strb    (cnn_wr_strb), .cnn_wr_ready   (cnn_wr_ready),
        .mem_valid      (mem_valid), .mem_write      (mem_write), .mem_addr       (mem_addr), .mem_wdata      (mem_wdata), .mem_wstrb      (mem_wstrb),
        .mem_rdata      (mem_rdata), .mem_ready      (mem_ready)
    );

    // DMA 
    logic dma_start, dma_busy, dma_done, dma_error;
    logic [31:0] dma_source_addr, dma_dest_addr, dma_length_words;

    dma_regs dma_regs_inst (
        .clk           (clk), .resetn        (resetn), .valid         (dma_valid), .write         (dma_write),
        .addr          (dma_addr), .wdata         (dma_wdata), .wstrb         (dma_wstrb), .rdata         (dma_rdata), .ready         (dma_ready),
        .dma_busy      (dma_busy), .dma_done      (dma_done), .dma_error     (dma_error), .dma_start     (dma_start),
        .source_addr   (dma_source_addr), .dest_addr     (dma_dest_addr), .length_words  (dma_length_words)
    );

    simple_dma dma_inst (
        .clk           (clk), .resetn        (resetn), .start         (dma_start),
        .src_addr      (dma_source_addr), .dst_addr      (dma_dest_addr), .length_words  (dma_length_words),
        .busy          (dma_busy), .done          (dma_done), .error         (dma_error),
        .rd_valid      (dma_rd_valid), .rd_addr       (dma_rd_addr), .rd_ready      (dma_rd_ready), .rd_data       (dma_rd_data),
        .wr_valid      (dma_wr_valid), .wr_addr       (dma_wr_addr), .wr_data       (dma_wr_data), .wr_strb       (dma_wr_strb), .wr_ready      (dma_wr_ready)
    );

    soc_ram #(
        .WORDS(4096),
        .INIT_FILE(RAM_INIT_FILE)
    ) ram_inst (
        .clk    (clk), .resetn (resetn), .valid  (mem_valid), .write  (mem_write), .addr   (mem_addr),
        .wdata  (mem_wdata), .wstrb  (mem_wstrb), .rdata  (mem_rdata), .ready  (mem_ready)
    );
endmodule
