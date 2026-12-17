`timescale 1ns / 1ps

// Basys 3 shell for laptop-streamed, overlapping road-image tiles.
module soc_top_fpga_vehicle_tile #(
    parameter RAM_INIT_FILE = "",
    parameter integer CLK_FREQ_HZ = 100_000_000,
    parameter integer UART_BAUD = 3_000_000,
    parameter WEIGHT_DIR = "runs/vehicle_tile/int8",
    parameter SIGMOID_FILE = "runs/vehicle_tile/int8/sigmoid_lut.hex",
    parameter integer SEG_ACTIVE_LOW = 1,
    parameter integer AN_ACTIVE_LOW = 1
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
    logic resetn;
    (* ASYNC_REG="TRUE" *) logic [1:0] reset_sync=2'b00;
    always_ff @(posedge clk or posedge reset_btn) begin
        if(reset_btn) reset_sync<=2'b00;
        else reset_sync<={reset_sync[0],1'b1};
    end
    assign resetn=reset_sync[1];

    logic [31:0] debug_pc,debug_instruction,debug_x1,debug_x2,debug_x3;
    logic cnn_start_event,adas_done,adas_decision;
    logic [31:0] cnn_input_addr,cnn_weight_addr,cnn_output_addr,cnn_output_count;
    logic [15:0] cnn_input_width,cnn_input_height,cnn_input_channels,cnn_output_channels;
    logic [7:0] cnn_kernel_size,cnn_stride;
    logic [2:0] adas_reason;
    logic [7:0] adas_global_max;
    logic [31:0] adas_activation_sum,adas_active_count;
    soc_top #(.RAM_INIT_FILE(RAM_INIT_FILE)) soc_core (
        .clk(clk),.resetn(resetn),.debug_pc(debug_pc),.debug_instruction(debug_instruction),
        .debug_x1(debug_x1),.debug_x2(debug_x2),.debug_x3(debug_x3),
        .cnn_accel_start(cnn_start_event),.cnn_input_addr(cnn_input_addr),
        .cnn_weight_addr(cnn_weight_addr),.cnn_output_addr(cnn_output_addr),
        .cnn_input_width(cnn_input_width),.cnn_input_height(cnn_input_height),
        .cnn_input_channels(cnn_input_channels),.cnn_output_channels(cnn_output_channels),
        .cnn_kernel_size(cnn_kernel_size),.cnn_stride(cnn_stride),
        .cnn_output_count_debug(cnn_output_count),.adas_done(adas_done),
        .adas_decision(adas_decision),.adas_reason(adas_reason),.adas_global_max(adas_global_max),
        .adas_activation_sum(adas_activation_sum),.adas_active_count(adas_active_count)
    );

    logic [1:0] bank_busy;
    logic ingress_we,ingress_bank,packet_start,tile_valid,packet_error;
    logic [14:0] ingress_addr;
    logic [7:0] ingress_data;
    logic [15:0] in_seq,in_width,in_height,in_index,in_count,in_x,in_y;
    wire write_bank = bank_busy[0]; // choose bank 0 when free, otherwise bank 1
    vehicle_tile_ingress #(.CLOCKS_PER_BIT(CLK_FREQ_HZ/UART_BAUD)) ingress (
        .clk(clk),.resetn(resetn),.uart_rx(uart_rx),.write_bank(write_bank),
        .pixel_we(ingress_we),.pixel_bank(ingress_bank),.pixel_addr(ingress_addr),.pixel_data(ingress_data),
        .frame_sequence(in_seq),.image_width(in_width),.image_height(in_height),
        .tile_index(in_index),.tile_count(in_count),.tile_x(in_x),.tile_y(in_y),
        .packet_start(packet_start),.tile_valid(tile_valid),.packet_error(packet_error)
    );

    logic [15:0] q_seq[0:1],q_width[0:1],q_height[0:1],q_index[0:1],q_x[0:1],q_y[0:1];
    logic q_bank[0:1];
    logic [15:0] active_seq,active_width,active_height,active_index,active_x,active_y;
    logic q_head,q_tail;
    logic [1:0] q_count;
    logic active_bank,core_start,core_busy,core_done,logit_we;
    logic [13:0] logit_addr;
    logic signed [7:0] logit_data;
    logic decoder_start,decoder_done,box_valid;
    logic [13:0] decoder_addr;
    logic signed [7:0] decoder_data;
    logic [7:0] box_x1,box_y1,box_x2,box_y2,box_score;
    logic [2:0] box_class;
    logic [4:0] result_count;
    logic result_clear,result_packet_done,tx_active;

    vehicle_tile_detector_core #(.WEIGHT_DIR(WEIGHT_DIR)) detector (
        .clk(clk),.resetn(resetn),.start(core_start),.start_bank(active_bank),
        .frame_we(ingress_we),.frame_write_bank(ingress_bank),.frame_addr(ingress_addr),.frame_data(ingress_data),
        .busy(core_busy),.done(core_done),.logit_we(logit_we),.logit_addr(logit_addr),.logit_data(logit_data)
    );

    (* ram_style = "block" *) logic signed [7:0] logits[0:7199];
    always_ff @(posedge clk) begin
        if(logit_we) logits[logit_addr]<=logit_data;
        decoder_data<=logits[decoder_addr];
    end

    vehicle_tile_box_decoder #(.SIGMOID_FILE(SIGMOID_FILE)) decoder (
        .clk(clk),.resetn(resetn),.start(decoder_start),.head_addr(decoder_addr),.head_data(decoder_data),
        .box_valid(box_valid),.box_x1(box_x1),.box_y1(box_y1),.box_x2(box_x2),.box_y2(box_y2),
        .box_class(box_class),.box_score(box_score),.done(decoder_done)
    );

    vehicle_tile_result_tx #(.CLK_FREQ_HZ(CLK_FREQ_HZ),.BAUD_RATE(UART_BAUD)) results (
        .clk(clk),.resetn(resetn),.clear(result_clear),.frame_sequence(active_seq),
        .tile_index(active_index),.tile_x(active_x),.tile_y(active_y),
        .image_width(active_width),.image_height(active_height),
        .box_valid(box_valid),.x1(box_x1),.y1(box_y1),.x2(box_x2),.y2(box_y2),
        .class_id(box_class),.score(box_score),.decode_done(decoder_done),
        .result_count(result_count),.packet_done(result_packet_done),.uart_tx(uart_tx)
    );

    always_ff @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            bank_busy<=0; q_head<=0; q_tail<=0; q_count<=0; active_bank<=0;
            core_start<=0; decoder_start<=0; result_clear<=0; tx_active<=0;
            active_seq<=0;active_width<=0;active_height<=0;active_index<=0;active_x<=0;active_y<=0;
            q_seq[0]<=0;q_seq[1]<=0;q_width[0]<=0;q_width[1]<=0;q_height[0]<=0;q_height[1]<=0;
            q_index[0]<=0;q_index[1]<=0;q_x[0]<=0;q_x[1]<=0;q_y[0]<=0;q_y[1]<=0;q_bank[0]<=0;q_bank[1]<=0;
        end else begin
            core_start<=0; decoder_start<=0; result_clear<=0;
            if(packet_start) bank_busy[write_bank]<=1;
            if(packet_error) bank_busy[ingress_bank]<=0;
            if(tile_valid) begin
                q_seq[q_tail]<=in_seq; q_width[q_tail]<=in_width; q_height[q_tail]<=in_height;
                q_index[q_tail]<=in_index; q_x[q_tail]<=in_x; q_y[q_tail]<=in_y; q_bank[q_tail]<=ingress_bank;
                q_tail<=~q_tail; bank_busy[ingress_bank]<=1;
            end
            if(q_count!=0 && !core_busy && !core_start && !tx_active) begin
                core_start<=1; active_bank<=q_bank[q_head];
                active_seq<=q_seq[q_head]; active_width<=q_width[q_head]; active_height<=q_height[q_head];
                active_index<=q_index[q_head]; active_x<=q_x[q_head]; active_y<=q_y[q_head];
                q_head<=~q_head;
            end
            case({tile_valid,(q_count!=0 && !core_busy && !core_start && !tx_active)})
                2'b10:q_count<=q_count+1'b1;
                2'b01:q_count<=q_count-1'b1;
                default:;
            endcase
            if(core_done) begin
                bank_busy[active_bank]<=0; decoder_start<=1; result_clear<=1; tx_active<=1;
            end
            if(result_packet_done) tx_active<=0;
        end
    end

    always_comb begin
        led=8'd0;
        led[0]=core_busy;
        led[1]=tx_active;
        led[2]=packet_error;
        led[3]=result_count!=0;
        led[7]=cnn_start_event;
    end
    sevenseg_4digit #(.SEG_ACTIVE_LOW(SEG_ACTIVE_LOW),.AN_ACTIVE_LOW(AN_ACTIVE_LOW)) display (
        .clk(clk),.resetn(resetn),.value({3'b000,result_count}),.seg(seg),.an(an),.dp(dp)
    );
endmodule

