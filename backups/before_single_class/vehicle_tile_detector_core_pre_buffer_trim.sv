`timescale 1ns / 1ps

// Single-MAC signed INT8 detector for 160x160 native-resolution grayscale tiles.
// Two input banks let UART fill one tile while this engine consumes the other.
module vehicle_tile_detector_core #(
    parameter integer TILE_SIZE = 160,
    parameter WEIGHT_DIR = "runs/vehicle_tile/int8"
)(
    input  logic clk,
    input  logic resetn,
    input  logic start,
    input  logic start_bank,
    input  logic frame_we,
    input  logic frame_write_bank,
    input  logic [14:0] frame_addr,
    input  logic [7:0] frame_data,
    output logic busy,
    output logic done,
    output logic logit_we,
    output logic [13:0] logit_addr,
    output logic signed [7:0] logit_data
);
    localparam integer FRAME_N = TILE_SIZE*TILE_SIZE;
    localparam integer BANK_N = (TILE_SIZE/2)*(TILE_SIZE/2)*8;
    localparam integer GRID = TILE_SIZE/8;
    localparam logic [2:0] IDLE=0, OUT_INIT=1, MAC_REQ=2, MAC_ACC=3,
                           WRITE_OUT=4, NEXT_LAYER=5, REQUANT=6;

    logic [2:0] state, layer;
    logic compute_bank;
    logic [6:0] oy, ox;
    logic [5:0] oc, ic;
    logic [1:0] ky, kx;
    logic [7:0] act_q;
    logic signed [7:0] weight_q;
    logic signed [31:0] accum;
    logic signed [7:0] result_q;

    (* ram_style="block" *) logic [7:0] frame_mem0 [0:FRAME_N-1];
    (* ram_style="block" *) logic [7:0] frame_mem1 [0:FRAME_N-1];
    (* ram_style="block" *) logic signed [7:0] fmap_a [0:BANK_N-1];
    (* ram_style="block" *) logic signed [7:0] fmap_b [0:BANK_N-1];

    logic signed [7:0] w0 [0:71], w1 [0:863], w2 [0:1727], w3 [0:2303], w4 [0:287];
    logic signed [31:0] b0 [0:7], b1 [0:11], b2 [0:15], b3 [0:15], b4 [0:17];
    logic signed [31:0] r0 [0:7], r1 [0:11], r2 [0:15], r3 [0:15], r4 [0:17];

    initial begin
        $readmemh({WEIGHT_DIR,"/conv1_weights.hex"},w0);
        $readmemh({WEIGHT_DIR,"/conv2_weights.hex"},w1);
        $readmemh({WEIGHT_DIR,"/conv3_weights.hex"},w2);
        $readmemh({WEIGHT_DIR,"/conv4_weights.hex"},w3);
        $readmemh({WEIGHT_DIR,"/head_weights.hex"},w4);
        $readmemh({WEIGHT_DIR,"/conv1_bias.hex"},b0); $readmemh({WEIGHT_DIR,"/conv1_requant.hex"},r0);
        $readmemh({WEIGHT_DIR,"/conv2_bias.hex"},b1); $readmemh({WEIGHT_DIR,"/conv2_requant.hex"},r1);
        $readmemh({WEIGHT_DIR,"/conv3_bias.hex"},b2); $readmemh({WEIGHT_DIR,"/conv3_requant.hex"},r2);
        $readmemh({WEIGHT_DIR,"/conv4_bias.hex"},b3); $readmemh({WEIGHT_DIR,"/conv4_requant.hex"},r3);
        $readmemh({WEIGHT_DIR,"/head_bias.hex"},b4);  $readmemh({WEIGHT_DIR,"/head_requant.hex"},r4);
    end

    integer in_w,in_h,in_c,out_w,out_h,out_c,stride,kernel,pad;
    integer iy,ix,in_index,weight_index,out_index;
    logic signed [31:0] bias_value,requant_value,mac_product,accum_next;
    logic signed [7:0] selected_weight;

    always_comb begin
        case(layer)
            0: begin in_w=TILE_SIZE; in_h=TILE_SIZE; in_c=1; out_w=TILE_SIZE/2; out_h=TILE_SIZE/2; out_c=8; stride=2; kernel=3; pad=1; end
            1: begin in_w=TILE_SIZE/2; in_h=TILE_SIZE/2; in_c=8; out_w=TILE_SIZE/4; out_h=TILE_SIZE/4; out_c=12; stride=2; kernel=3; pad=1; end
            2: begin in_w=TILE_SIZE/4; in_h=TILE_SIZE/4; in_c=12; out_w=GRID; out_h=GRID; out_c=16; stride=2; kernel=3; pad=1; end
            3: begin in_w=GRID; in_h=GRID; in_c=16; out_w=GRID; out_h=GRID; out_c=16; stride=1; kernel=3; pad=1; end
            default: begin in_w=GRID; in_h=GRID; in_c=16; out_w=GRID; out_h=GRID; out_c=18; stride=1; kernel=1; pad=0; end
        endcase
        iy=oy*stride+ky-pad;
        ix=ox*stride+kx-pad;
        in_index=(iy*in_w+ix)*in_c+ic;
        weight_index=((oc*in_c+ic)*kernel+ky)*kernel+kx;
        out_index=(oy*out_w+ox)*out_c+oc;
        selected_weight=0; bias_value=0; requant_value=0;
        case(layer)
            0: begin selected_weight=w0[weight_index]; bias_value=b0[oc]; requant_value=r0[oc]; end
            1: begin selected_weight=w1[weight_index]; bias_value=b1[oc]; requant_value=r1[oc]; end
            2: begin selected_weight=w2[weight_index]; bias_value=b2[oc]; requant_value=r2[oc]; end
            3: begin selected_weight=w3[weight_index]; bias_value=b3[oc]; requant_value=r3[oc]; end
            default: begin selected_weight=w4[weight_index]; bias_value=b4[oc]; requant_value=r4[oc]; end
        endcase
        mac_product=$signed({{24{act_q[7]}},act_q})*$signed({{24{weight_q[7]}},weight_q});
        accum_next=accum+mac_product;
    end

    function automatic logic signed [7:0] requantize(
        input logic signed [31:0] value,
        input logic signed [31:0] multiplier,
        input logic apply_relu
    );
        logic signed [63:0] product,rounded;
        begin
            product=$signed({{32{value[31]}},value})*$signed({{32{multiplier[31]}},multiplier});
            if(product>=0) rounded=(product+64'sd8388608)>>>24;
            else rounded=-(((-product)+64'sd8388608)>>>24);
            if(apply_relu && rounded<0) requantize=0;
            else if(rounded>127) requantize=127;
            else if(rounded< -127) requantize=-127;
            else requantize=rounded[7:0];
        end
    endfunction

    // Keep inferred memories out of the asynchronously reset control process.
    // Vivado cannot map RAMs whose write process is reset-sensitive.
    always_ff @(posedge clk) begin
        if(frame_we && frame_addr<FRAME_N) begin
            if(frame_write_bank) frame_mem1[frame_addr]<=frame_data;
            else frame_mem0[frame_addr]<=frame_data;
        end
        if(state==WRITE_OUT) begin
            if(layer==0 || layer==2 || layer==4) fmap_a[out_index]<=result_q;
            else fmap_b[out_index]<=result_q;
        end
    end

    // RAM read data is intentionally not reset. It is consumed only after a
    // MAC_REQ cycle, allowing the large frame/feature arrays to infer BRAM.
    always_ff @(posedge clk) begin
        if(state==MAC_REQ) begin
            if(iy<0 || iy>=in_h || ix<0 || ix>=in_w) act_q<=0;
            else case(layer)
                0: if(compute_bank) act_q<={1'b0,frame_mem1[in_index][7:1]}; else act_q<={1'b0,frame_mem0[in_index][7:1]};
                1: act_q<=fmap_a[in_index];
                2: act_q<=fmap_b[in_index];
                3: act_q<=fmap_a[in_index];
                default: act_q<=fmap_b[in_index];
            endcase
        end
    end

    always_ff @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            weight_q<=0; logit_we<=0; logit_addr<=0; logit_data<=0;
        end else begin
            logit_we<=0;
            if(state==MAC_REQ) begin
                weight_q<=selected_weight;
            end
            if(state==WRITE_OUT) begin
                if(layer==4) begin
                    logit_we<=1'b1;
                    logit_addr<=out_index[13:0];
                    logit_data<=result_q;
                end
            end
        end
    end

    always_ff @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            state<=IDLE; layer<=0; compute_bank<=0; oy<=0; ox<=0; oc<=0; ic<=0; ky<=0; kx<=0;
            accum<=0; result_q<=0; busy<=0; done<=0;
        end else begin
            done<=0;
            case(state)
                IDLE: if(start) begin compute_bank<=start_bank; layer<=0; oy<=0; ox<=0; oc<=0; busy<=1; state<=OUT_INIT; end
                OUT_INIT: begin accum<=bias_value; ic<=0; ky<=0; kx<=0; state<=MAC_REQ; end
                MAC_REQ: state<=MAC_ACC;
                MAC_ACC: begin
                    accum<=accum_next;
                    if(ic==in_c-1 && kx==kernel-1 && ky==kernel-1) begin
                        state<=REQUANT;
                    end else if(ic!=in_c-1) begin ic<=ic+1'b1; state<=MAC_REQ; end
                    else begin
                        ic<=0;
                        if(kx!=kernel-1) kx<=kx+1'b1;
                        else begin kx<=0; ky<=ky+1'b1; end
                        state<=MAC_REQ;
                    end
                end
                REQUANT: begin result_q<=requantize(accum,requant_value,layer<4); state<=WRITE_OUT; end
                WRITE_OUT: begin
                    if(oc!=out_c-1) oc<=oc+1'b1;
                    else begin
                        oc<=0;
                        if(ox!=out_w-1) ox<=ox+1'b1;
                        else begin ox<=0; if(oy!=out_h-1) oy<=oy+1'b1; else state<=NEXT_LAYER; end
                    end
                    if(!(oy==out_h-1 && ox==out_w-1 && oc==out_c-1)) state<=OUT_INIT;
                end
                NEXT_LAYER: begin
                    if(layer==4) begin busy<=0; done<=1; state<=IDLE; end
                    else begin layer<=layer+1'b1; oy<=0; ox<=0; oc<=0; state<=OUT_INIT; end
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
