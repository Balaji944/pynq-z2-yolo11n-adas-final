`timescale 1ns / 1ps

// Combined RISC-V SoC and laptop-to-FPGA vehicle-detection demonstration top.
module soc_adas_vehicle_top #(
    parameter RAM_INIT_FILE = "",
    parameter WEIGHT_DIR = "runs/tiny_grid/int8_full",
    parameter SIGMOID_FILE = "runs/tiny_grid/int8_full/sigmoid_lut.hex",
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer UART_BAUD = 115_200
)(
    input logic clk,
    input logic reset_btn,
    input logic uart_rx,
    output logic uart_tx,
    output logic [7:0] led,
    output logic [6:0] seg,
    output logic [3:0] an,
    output logic dp
);
    (* ASYNC_REG="TRUE" *) logic [1:0] reset_sync=0;
    logic resetn;
    always_ff @(posedge clk or posedge reset_btn) begin
        if (reset_btn) reset_sync<=0;
        else reset_sync<={reset_sync[0],1'b1};
    end
    assign resetn=reset_sync[1];

    // Keep the existing RISC-V/CNN SoC active alongside the separate image
    // detector. The detector is started by a complete UART frame below.
    logic [31:0] pc,insn,x1,x2,x3,c_in,c_w,c_out,c_count,c_sum,c_active;
    logic [15:0] c_iw,c_ih,c_ic,c_oc;
    logic [7:0] c_ks,c_stride,c_max;
    logic c_start,c_done,c_decision;
    logic [2:0] c_reason;
    soc_top #(.RAM_INIT_FILE(RAM_INIT_FILE)) riscv_soc (
        .clk(clk),.resetn(resetn),.debug_pc(pc),.debug_instruction(insn),
        .debug_x1(x1),.debug_x2(x2),.debug_x3(x3),.cnn_accel_start(c_start),
        .cnn_input_addr(c_in),.cnn_weight_addr(c_w),.cnn_output_addr(c_out),
        .cnn_input_width(c_iw),.cnn_input_height(c_ih),.cnn_input_channels(c_ic),
        .cnn_output_channels(c_oc),.cnn_kernel_size(c_ks),.cnn_stride(c_stride),
        .cnn_output_count_debug(c_count),.adas_done(c_done),.adas_decision(c_decision),
        .adas_reason(c_reason),.adas_global_max(c_max),.adas_activation_sum(c_sum),
        .adas_active_count(c_active)
    );

    logic frame_we,frame_done,packet_error;
    logic [13:0] frame_addr;
    logic [7:0] frame_data;
    logic [15:0] frame_sequence;
    road_image_ingress #(.CLK_FREQ_HZ(CLK_FREQ_HZ),.BAUD_RATE(UART_BAUD)) image_ingress (
        .clk(clk),.resetn(resetn),.uart_rx(uart_rx),.pixel_write(frame_we),
        .pixel_addr(frame_addr),.pixel_data(frame_data),.frame_sequence(frame_sequence),
        .frame_done(frame_done),.packet_error(packet_error)
    );

    logic detector_busy,cnn_done,logit_we;
    logic [12:0] logit_addr;
    logic signed [7:0] logit_data;
    tiny_grid_detector_core #(.WEIGHT_DIR(WEIGHT_DIR)) detector (
        .clk(clk),.resetn(resetn),.start(frame_done),.frame_we(frame_we),
        .frame_addr(frame_addr),.frame_data(frame_data),.busy(detector_busy),
        .done(cnn_done),.logit_we(logit_we),.logit_addr(logit_addr),.logit_data(logit_data)
    );

    (* ram_style="block" *) logic signed [7:0] head_logits [0:4319];
    logic [12:0] head_addr;
    logic signed [7:0] head_data;
    always_ff @(posedge clk) begin
        if (logit_we) head_logits[logit_addr] <= logit_data;
        head_data <= head_logits[head_addr];
    end

    logic box_valid,decode_done;
    logic [6:0] box_x1,box_y1,box_x2,box_y2;
    logic [2:0] box_class;
    logic [7:0] box_score;
    tiny_grid_box_decoder #(.SIGMOID_FILE(SIGMOID_FILE)) box_decoder (
        .clk(clk),.resetn(resetn),.start(cnn_done),.head_addr(head_addr),.head_data(head_data),
        .box_valid(box_valid),.box_x1(box_x1),.box_y1(box_y1),.box_x2(box_x2),.box_y2(box_y2),
        .box_class(box_class),.box_score(box_score),.done(decode_done)
    );

    logic [4:0] detection_count;
    logic packet_done,alert_sticky;
    road_detection_tx #(.CLK_FREQ_HZ(CLK_FREQ_HZ),.BAUD_RATE(UART_BAUD)) result_sender (
        .clk(clk),.resetn(resetn),.clear(frame_done),.frame_sequence(frame_sequence),
        .box_valid(box_valid),.x1(box_x1),.y1(box_y1),.x2(box_x2),.y2(box_y2),
        .class_id(box_class),.score(box_score),.decode_done(decode_done),
        .result_count(detection_count),.packet_done(packet_done),.uart_tx(uart_tx)
    );

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) alert_sticky<=0;
        else if (frame_done) alert_sticky<=0;
        else if (box_valid && box_score >= 8'd180) alert_sticky<=1;
    end
    always_comb begin
        led=0;
        led[0]=detector_busy;
        led[1]=packet_done;
        led[2]=alert_sticky;
        led[3]=packet_error | c_decision;
        led[7:4]=detection_count[3:0];
    end
    sevenseg_4digit display_inst (
        .clk(clk),.resetn(resetn),.value({3'b000,detection_count}),.seg(seg),.an(an),.dp(dp)
    );
endmodule
