`timescale 1ns / 1ps

module axis_vehicle_cnn_top #(
    parameter integer TILE_SIZE       = 160,
    parameter integer SCORE_THRESHOLD = 64,
    parameter WEIGHT_DIR              = "runs/vehicle_tile/int8",
    parameter SIGMOID_FILE            = "runs/vehicle_tile/int8/sigmoid_lut.hex"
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

    axis_vehicle_cnn_core #(
        .TILE_SIZE       (TILE_SIZE),
        .SCORE_THRESHOLD (SCORE_THRESHOLD),
        .WEIGHT_DIR      (WEIGHT_DIR),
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