`timescale 1ns / 1ps

module axis_rgb_yolo_top #(
    parameter integer SCORE_THRESHOLD = 76,
    parameter WEIGHT_FILE  = "runs/rgb_yolo256/int8/all_weights_32b.hex",
    parameter BIAS_FILE    = "runs/rgb_yolo256/int8/all_bias_32b.hex",
    parameter REQUANT_FILE = "runs/rgb_yolo256/int8/all_requant_32b.hex",
    parameter SIGMOID_FILE = "runs/rgb_yolo256/int8/sigmoid_lut.hex"
)(
    input  wire        aclk,
    input  wire        aresetn,

    input  wire [31:0] s_axis_tdata,
    input  wire [3:0]  s_axis_tkeep,
    input  wire        s_axis_tlast,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,

    output wire [31:0] m_axis_tdata,
    output wire [3:0]  m_axis_tkeep,
    output wire        m_axis_tlast,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready
);

    axis_rgb_yolo_core #(
        .SCORE_THRESHOLD (SCORE_THRESHOLD),
        .WEIGHT_FILE     (WEIGHT_FILE),
        .BIAS_FILE       (BIAS_FILE),
        .REQUANT_FILE    (REQUANT_FILE),
        .SIGMOID_FILE    (SIGMOID_FILE)
    ) u_core (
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
        .m_axis_tready (m_axis_tready)
    );

endmodule
