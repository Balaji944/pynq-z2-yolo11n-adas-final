`timescale 1ns / 1ps

// Decodes INT8 tile logits using the trained 256-entry sigmoid table.
// Pipelined sigmoid lookup (DECODE_SIG) -> box geometry/score (DECODE_BOX) for 100 MHz timing.
module vehicle_tile_box_decoder #(
    parameter integer TILE_SIZE=160,
    parameter integer SCORE_THRESHOLD=90,
    parameter SIGMOID_FILE="runs/vehicle_tile/int8/sigmoid_lut.hex"
)(
    input logic clk,
    input logic resetn,
    input logic start,
    output logic [13:0] head_addr,
    input logic signed [7:0] head_data,
    output logic box_valid,
    output logic [7:0] box_x1,box_y1,box_x2,box_y2,
    output logic [2:0] box_class,
    output logic [7:0] box_score,
    output logic done
);
    localparam integer GRID=TILE_SIZE/8;
    localparam integer CELL=TILE_SIZE/GRID;
    localparam logic [2:0] IDLE=3'd0, READ_ADDR=3'd1, READ_DATA=3'd2, DECODE_SIG=3'd3, DECODE_BOX=3'd4;
    logic [2:0] state;
    logic [7:0] sigmoid_lut [0:255];
    logic [7:0] fields[0:5];
    logic [4:0] gx,gy;
    logic [1:0] anchor;
    logic [3:0] field_index;

    logic [7:0] ptx_r,pty_r,pw_r,ph_r,pobj_r,pcls_r;
    logic [15:0] score_product;
    logic [7:0] score_value;
    logic [7:0] cx,cy,width_px,height_px;
    logic [8:0] cell_idx;
    logic [13:0] cell_base;
    logic [4:0] anchor_off;

    initial $readmemh(SIGMOID_FILE,sigmoid_lut);

    always_comb begin
        cell_idx   = ({4'd0,gy}<<4) + ({4'd0,gy}<<2) + {4'd0,gx};
        cell_base  = ({5'd0,cell_idx}<<4) + ({5'd0,cell_idx}<<1);
        anchor_off = ({3'd0,anchor}<<2) + ({3'd0,anchor}<<1) + {1'b0,field_index};
        head_addr  = cell_base + {9'd0,anchor_off};

        score_product = {8'd0,pobj_r} * {8'd0,pcls_r};
        score_value   = (score_product + 16'd127) >> 8;
        cx = gx * CELL + (({8'd0,ptx_r} * CELL) >> 8);
        cy = gy * CELL + (({8'd0,pty_r} * CELL) >> 8);
        case(anchor)
            2'd0:    begin width_px=({8'd0,pw_r}*16'd32)>>8;  height_px=({8'd0,ph_r}*16'd32)>>8;  end
            2'd1:    begin width_px=({8'd0,pw_r}*16'd77)>>8;  height_px=({8'd0,ph_r}*16'd58)>>8;  end
            default: begin width_px=({8'd0,pw_r}*16'd154)>>8; height_px=({8'd0,ph_r}*16'd102)>>8; end
        endcase
    end

    always_ff @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            state<=IDLE; gx<=0; gy<=0; anchor<=0; field_index<=0;
            ptx_r<=0; pty_r<=0; pw_r<=0; ph_r<=0; pobj_r<=0; pcls_r<=0;
            box_valid<=0; box_x1<=0; box_y1<=0; box_x2<=0; box_y2<=0;
            box_class<=0; box_score<=0; done<=0;
            for(integer j=0;j<6;j=j+1) fields[j]<=0;
        end else begin
            box_valid<=0; done<=0;
            case(state)
                IDLE: if(start) begin gx<=0; gy<=0; anchor<=0; field_index<=0; state<=READ_ADDR; end
                READ_ADDR: state<=READ_DATA;
                READ_DATA: begin
                    fields[field_index]<=head_data[7:0];
                    if(field_index==5) state<=DECODE_SIG;
                    else begin field_index<=field_index+1'b1; state<=READ_ADDR; end
                end
                DECODE_SIG: begin
                    ptx_r  <= sigmoid_lut[fields[0]];
                    pty_r  <= sigmoid_lut[fields[1]];
                    pw_r   <= sigmoid_lut[fields[2]];
                    ph_r   <= sigmoid_lut[fields[3]];
                    pobj_r <= sigmoid_lut[fields[4]];
                    pcls_r <= sigmoid_lut[fields[5]];
                    state  <= DECODE_BOX;
                end
                DECODE_BOX: begin
                    if(score_value>=SCORE_THRESHOLD && width_px!=0 && height_px!=0) begin
                        box_x1 <= (cx>(width_px>>1)) ? cx-(width_px>>1) : 0;
                        box_y1 <= (cy>(height_px>>1)) ? cy-(height_px>>1) : 0;
                        box_x2 <= (cx+(width_px>>1)>TILE_SIZE) ? TILE_SIZE : cx+(width_px>>1);
                        box_y2 <= (cy+(height_px>>1)>TILE_SIZE) ? TILE_SIZE : cy+(height_px>>1);
                        box_class<=3'd0; box_score<=score_value; box_valid<=1'b1;
                    end
                    field_index<=0;
                    if(anchor!=2) anchor<=anchor+1'b1;
                    else begin
                        anchor<=0;
                        if(gx!=GRID-1) gx<=gx+1'b1;
                        else begin gx<=0; if(gy!=GRID-1) gy<=gy+1'b1; else begin state<=IDLE; done<=1'b1; end end
                    end
                    if(!(gy==GRID-1 && gx==GRID-1 && anchor==2)) state<=READ_ADDR;
                end
                default: state<=IDLE;
            endcase
        end
    end
endmodule