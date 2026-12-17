`timescale 1ns / 1ps

module axis_rgb_yolo_core #(
    parameter integer SCORE_THRESHOLD = 76,
    parameter WEIGHT_FILE  = "runs/rgb_yolo256/int8/all_weights_32b.hex",
    parameter BIAS_FILE    = "runs/rgb_yolo256/int8/all_bias_32b.hex",
    parameter REQUANT_FILE = "runs/rgb_yolo256/int8/all_requant_32b.hex",
    parameter SIGMOID_FILE = "runs/rgb_yolo256/int8/sigmoid_lut.hex"
)(
    input  logic        aclk,
    input  logic        aresetn,

    input  logic [31:0] s_axis_tdata,
    input  logic [3:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,

    output logic [31:0] m_axis_tdata,
    output logic [3:0]  m_axis_tkeep,
    output logic        m_axis_tlast,
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready
);

    logic        imem_valid;
    logic [31:0] imem_addr;
    logic [31:0] imem_rdata;

    logic        cnn_cmd_valid;
    logic [2:0]  cnn_funct3;
    logic [31:0] cnn_rs1_data;
    logic [31:0] cnn_rs2_data;
    logic [31:0] cnn_rd_data;
    logic        cnn_ready;

    rgb_yolo_rom u_rom (
        .addr (imem_addr[13:2]),
        .data (imem_rdata)
    );

    rv32i_core u_riscv (
        .clk           (aclk),
        .resetn        (aresetn),
        .imem_valid    (imem_valid),
        .imem_addr     (imem_addr),
        .imem_rdata    (imem_rdata),
        .imem_ready    (1'b1),
        .dmem_valid    (),
        .dmem_write    (),
        .dmem_addr     (),
        .dmem_wdata    (),
        .dmem_wstrb    (),
        .dmem_rdata    (32'd0),
        .dmem_ready    (1'b1),
        .cnn_cmd_valid (cnn_cmd_valid),
        .cnn_funct3    (cnn_funct3),
        .cnn_rs1_data  (cnn_rs1_data),
        .cnn_rs2_data  (cnn_rs2_data),
        .cnn_rd_data   (cnn_rd_data),
        .cnn_ready     (cnn_ready)
    );

    rgb_yolo256_accel #(
        .SCORE_THRESHOLD (SCORE_THRESHOLD),
        .WEIGHT_FILE     (WEIGHT_FILE),
        .BIAS_FILE       (BIAS_FILE),
        .REQUANT_FILE    (REQUANT_FILE),
        .SIGMOID_FILE    (SIGMOID_FILE)
    ) u_accel (
        .aclk          (aclk),
        .aresetn       (aresetn),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tkeep  (s_axis_tkeep),
        .s_axis_tlast  (s_axis_tlast),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tready (s_axis_tready),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tkeep  (m_axis_tkeep),
        .m_axis_tlast  (m_axis_tlast),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tready (m_axis_tready),
        .cmd_valid     (cnn_cmd_valid),
        .cmd_funct3    (cnn_funct3),
        .cmd_rs1       (cnn_rs1_data),
        .cmd_rs2       (cnn_rs2_data),
        .cmd_rd        (cnn_rd_data),
        .cmd_ready     (cnn_ready)
    );

endmodule
