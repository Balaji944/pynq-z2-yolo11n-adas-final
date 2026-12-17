`timescale 1ns / 1ps

// Converts the CNN's 12x12x(3*10) quantized logits into FPGA-generated boxes.
// The host receives coordinates/classes/scores; it does not run the detector.
module tiny_grid_box_decoder #(
    parameter integer SCORE_THRESHOLD = 64,
    parameter SIGMOID_FILE = "runs/tiny_grid/int8/sigmoid_lut.hex"
)(
    input  logic clk,
    input  logic resetn,
    input  logic start,
    output logic [12:0] head_addr,
    input  logic signed [7:0] head_data,
    output logic box_valid,
    output logic [6:0] box_x1, box_y1, box_x2, box_y2,
    output logic [2:0] box_class,
    output logic [7:0] box_score,
    output logic done
);
    localparam logic [1:0] IDLE=0, READ_ADDR=1, READ_DATA=2, DECODE=3;
    logic [1:0] state;
    logic [7:0] sigmoid_lut [0:255];
    logic [7:0] fields [0:9];
    logic [3:0] gx, gy;
    logic [1:0] anchor;
    logic [3:0] field_index;
    logic [7:0] ptx, pty, pw, ph, pobj;
    logic [7:0] best_class_probability;
    logic [2:0] best_class;
    logic [15:0] score_product;
    logic [7:0] score_value;
    logic [6:0] cx, cy, width_px, height_px;
    integer i;

    initial $readmemh(SIGMOID_FILE, sigmoid_lut);

    always_comb begin
        head_addr = ((gy * 12 + gx) * 30) + anchor * 10 + field_index;
        ptx = sigmoid_lut[fields[0]];
        pty = sigmoid_lut[fields[1]];
        pw  = sigmoid_lut[fields[2]];
        ph  = sigmoid_lut[fields[3]];
        pobj = sigmoid_lut[fields[4]];
        best_class_probability = 0;
        best_class = 0;
        for (i=0; i<5; i=i+1) begin
            if (sigmoid_lut[fields[5+i]] > best_class_probability) begin
                best_class_probability = sigmoid_lut[fields[5+i]];
                best_class = i[2:0];
            end
        end
        score_product = {8'd0,pobj} * {8'd0,best_class_probability};
        score_value = (score_product + 16'd127) >> 8;
        cx = gx * 8 + (({8'd0,ptx} * 16'd8) >> 8);
        cy = gy * 8 + (({8'd0,pty} * 16'd8) >> 8);
        case (anchor)
            0: begin width_px=({8'd0,pw}*16'd19)>>8; height_px=({8'd0,ph}*16'd19)>>8; end
            1: begin width_px=({8'd0,pw}*16'd46)>>8; height_px=({8'd0,ph}*16'd35)>>8; end
            default: begin width_px=({8'd0,pw}*16'd92)>>8; height_px=({8'd0,ph}*16'd61)>>8; end
        endcase
    end

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state<=IDLE; gx<=0; gy<=0; anchor<=0; field_index<=0;
            box_valid<=0; box_x1<=0; box_y1<=0; box_x2<=0; box_y2<=0;
            box_class<=0; box_score<=0; done<=0;
            for (integer j=0;j<10;j=j+1) fields[j]<=0;
        end else begin
            box_valid<=0; done<=0;
            case (state)
                IDLE: if (start) begin gx<=0; gy<=0; anchor<=0; field_index<=0; state<=READ_ADDR; end
                READ_ADDR: state<=READ_DATA;
                READ_DATA: begin
                    fields[field_index] <= head_data[7:0];
                    if (field_index == 9) state<=DECODE;
                    else begin field_index<=field_index+1'b1; state<=READ_ADDR; end
                end
                DECODE: begin
                    if (score_value >= SCORE_THRESHOLD && width_px != 0 && height_px != 0) begin
                        box_x1 <= (cx > (width_px>>1)) ? cx-(width_px>>1) : 0;
                        box_y1 <= (cy > (height_px>>1)) ? cy-(height_px>>1) : 0;
                        box_x2 <= (cx+(width_px>>1) > 96) ? 7'd96 : cx+(width_px>>1);
                        box_y2 <= (cy+(height_px>>1) > 96) ? 7'd96 : cy+(height_px>>1);
                        box_class <= best_class;
                        box_score <= score_value;
                        box_valid <= 1;
                    end
                    field_index<=0;
                    if (anchor != 2) anchor<=anchor+1'b1;
                    else begin
                        anchor<=0;
                        if (gx != 11) gx<=gx+1'b1;
                        else begin
                            gx<=0;
                            if (gy != 11) gy<=gy+1'b1;
                            else begin state<=IDLE; done<=1; end
                        end
                    end
                    if (!(gy==11 && gx==11 && anchor==2)) state<=READ_ADDR;
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule
