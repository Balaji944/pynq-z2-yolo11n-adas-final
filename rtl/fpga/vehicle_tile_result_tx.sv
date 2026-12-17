`timescale 1ns / 1ps

// Sends one ordered TRES response per processed tile, retaining the top 16 boxes.
// Header: TRES, sequence[15:0], tile_index[15:0], count[7:0].
// Record: class, score, then global x1/y1/x2/y2 as little-endian 16-bit values.
// Two-stage box insertion pipeline eliminates high-fanout clock-enable critical paths.
module vehicle_tile_result_tx #(
    parameter integer CLK_FREQ_HZ=100_000_000,
    parameter integer BAUD_RATE=3_000_000,
    parameter integer MAX_BOXES=16
)(
    input logic clk,
    input logic resetn,
    input logic clear,
    input logic [15:0] frame_sequence,
    input logic [15:0] tile_index,
    input logic [15:0] tile_x,tile_y,
    input logic [15:0] image_width,image_height,
    input logic box_valid,
    input logic [7:0] x1,y1,x2,y2,
    input logic [2:0] class_id,
    input logic [7:0] score,
    input logic decode_done,
    output logic [4:0] result_count,
    output logic packet_done,
    output logic uart_tx
);
    localparam logic [2:0] COLLECT=0, TX_PREP=1, TX_START=2, WAIT_BUSY=3, WAIT_DONE=4, FINISHED=5;
    logic [2:0] state;
    logic [15:0] bx1[0:MAX_BOXES-1],by1[0:MAX_BOXES-1],bx2[0:MAX_BOXES-1],by2[0:MAX_BOXES-1];
    logic [2:0] bclass[0:MAX_BOXES-1];
    logic [7:0] bscore[0:MAX_BOXES-1];
    logic [15:0] seq_latched,tile_latched;
    logic [15:0] crc;
    logic [7:0] tx_index,tx_data;
    logic [7:0] total_bytes;
    logic [3:0] rec_idx,fld_idx;
    logic tx_start,tx_busy;

    // Two-stage box insertion registers
    logic [MAX_BOXES-1:0] gt_mask_comb;
    logic                 will_insert_comb;
    logic                 ins_pending_q;
    logic [MAX_BOXES-1:0] ins_gt_mask_q;
    logic [4:0]           ins_rcount_q;
    logic [15:0]          ins_x1_q,ins_y1_q,ins_x2_q,ins_y2_q;
    logic [2:0]           ins_class_q;
    logic [7:0]           ins_score_q;
    logic                 decode_seen_q;
    integer insert_pos_comb,scan_index;

    always_comb begin
        for(scan_index=0;scan_index<MAX_BOXES;scan_index=scan_index+1)
            gt_mask_comb[scan_index]=(scan_index<result_count)&&(score>bscore[scan_index]);
        will_insert_comb=(result_count<MAX_BOXES)||(|gt_mask_comb);

        insert_pos_comb=MAX_BOXES;
        for(scan_index=0;scan_index<MAX_BOXES;scan_index=scan_index+1)
            if(ins_gt_mask_q[scan_index]&&insert_pos_comb==MAX_BOXES) insert_pos_comb=scan_index;
        if(ins_rcount_q<MAX_BOXES&&insert_pos_comb==MAX_BOXES) insert_pos_comb=ins_rcount_q;
    end

    function automatic logic [15:0] crc16_byte(input logic [15:0] c_in,input logic [7:0] value);
        logic [15:0] c;
        integer j;
        begin
            c=c_in^{value,8'h00};
            for(j=0;j<8;j=j+1) c=c[15]?((c<<1)^16'h1021):(c<<1);
            crc16_byte=c;
        end
    endfunction

    function automatic logic [7:0] packet_byte(
        input logic [7:0] index,
        input logic [3:0] r_idx,
        input logic [3:0] f_idx
    );
        begin
            case(index)
                8'd0: packet_byte=8'h54;
                8'd1: packet_byte=8'h52;
                8'd2: packet_byte=8'h45;
                8'd3: packet_byte=8'h53;
                8'd4: packet_byte=seq_latched[7:0];
                8'd5: packet_byte=seq_latched[15:8];
                8'd6: packet_byte=tile_latched[7:0];
                8'd7: packet_byte=tile_latched[15:8];
                8'd8: packet_byte={3'b000,result_count};
                default: begin
                    if(index < total_bytes - 8'd2) begin
                        case(f_idx)
                            4'd0: packet_byte={5'd0,bclass[r_idx]};
                            4'd1: packet_byte=bscore[r_idx];
                            4'd2: packet_byte=bx1[r_idx][7:0];
                            4'd3: packet_byte=bx1[r_idx][15:8];
                            4'd4: packet_byte=by1[r_idx][7:0];
                            4'd5: packet_byte=by1[r_idx][15:8];
                            4'd6: packet_byte=bx2[r_idx][7:0];
                            4'd7: packet_byte=bx2[r_idx][15:8];
                            4'd8: packet_byte=by2[r_idx][7:0];
                            default: packet_byte=by2[r_idx][15:8];
                        endcase
                    end else if(index == total_bytes - 8'd2) begin
                        packet_byte=crc[7:0];
                    end else begin
                        packet_byte=crc[15:8];
                    end
                end
            endcase
        end
    endfunction

    function automatic logic [15:0] clamp_add(input logic [15:0] offset,input logic [7:0] local_value,input logic [15:0] limit);
        logic [16:0] sum;
        begin
            sum={1'b0,offset}+local_value;
            clamp_add=(sum>limit)?limit:sum[15:0];
        end
    endfunction

    uart_tx_byte #(.CLK_FREQ_HZ(CLK_FREQ_HZ),.BAUD_RATE(BAUD_RATE)) tx_inst(
        .clk(clk),.resetn(resetn),.start(tx_start),.data(tx_data),.tx(uart_tx),.busy(tx_busy)
    );

    // Stage 2: shift & insert registered box candidate into sorted top-16 table
    always_ff @(posedge clk) begin
        if(!clear && ins_pending_q && insert_pos_comb<MAX_BOXES) begin
            for(integer j=MAX_BOXES-1;j>0;j=j-1) begin
                if(j>insert_pos_comb && j<=ins_rcount_q) begin
                    bx1[j]<=bx1[j-1]; by1[j]<=by1[j-1]; bx2[j]<=bx2[j-1]; by2[j]<=by2[j-1];
                    bclass[j]<=bclass[j-1]; bscore[j]<=bscore[j-1];
                end
            end
            bx1[insert_pos_comb]<=ins_x1_q;
            by1[insert_pos_comb]<=ins_y1_q;
            bx2[insert_pos_comb]<=ins_x2_q;
            by2[insert_pos_comb]<=ins_y2_q;
            bclass[insert_pos_comb]<=ins_class_q;
            bscore[insert_pos_comb]<=ins_score_q;
        end
    end

    always_ff @(posedge clk or negedge resetn) begin
        if(!resetn) begin
            state<=COLLECT; result_count<=0; packet_done<=0; seq_latched<=0; tile_latched<=0;
            crc<=16'hFFFF; tx_index<=0; tx_data<=0; tx_start<=0; total_bytes<=11;
            rec_idx<=0; fld_idx<=0;
            ins_pending_q<=0; ins_gt_mask_q<=0; ins_rcount_q<=0;
            ins_x1_q<=0; ins_y1_q<=0; ins_x2_q<=0; ins_y2_q<=0; ins_class_q<=0; ins_score_q<=0;
            decode_seen_q<=0;
        end else begin
            packet_done<=0; tx_start<=0; ins_pending_q<=0;
            if(clear) begin
                result_count<=0; seq_latched<=frame_sequence; tile_latched<=tile_index;
                crc<=16'hFFFF; rec_idx<=0; fld_idx<=0; decode_seen_q<=0; state<=COLLECT;
            end else begin
                // Stage 1: parallel score comparison + coordinate clamp
                if(box_valid && will_insert_comb) begin
                    ins_pending_q<=1'b1;
                    ins_gt_mask_q<=gt_mask_comb;
                    ins_rcount_q<=result_count;
                    ins_x1_q<=clamp_add(tile_x,x1,image_width);
                    ins_y1_q<=clamp_add(tile_y,y1,image_height);
                    ins_x2_q<=clamp_add(tile_x,x2,image_width);
                    ins_y2_q<=clamp_add(tile_y,y2,image_height);
                    ins_class_q<=class_id;
                    ins_score_q<=score;
                    if(result_count<MAX_BOXES) result_count<=result_count+1'b1;
                end

                case(state)
                    COLLECT: begin
                        if(decode_done) decode_seen_q<=1'b1;
                        if((decode_done || decode_seen_q) && !box_valid && !ins_pending_q) begin
                            total_bytes<=8'd11 + result_count*8'd10;
                            tx_index<=8'd0; rec_idx<=4'd0; fld_idx<=4'd0; crc<=16'hFFFF;
                            decode_seen_q<=1'b0;
                            state<=TX_PREP;
                        end
                    end
                    TX_PREP: if(!tx_busy) begin
                        tx_data<=packet_byte(tx_index,rec_idx,fld_idx);
                        state<=TX_START;
                    end
                    TX_START: begin
                        tx_start<=1'b1;
                        // Host CRC covers sequence onward; the four-byte TRES magic is excluded.
                        if(tx_index>=8'd4 && tx_index<total_bytes-8'd2)
                            crc<=crc16_byte(crc,tx_data);
                        state<=WAIT_BUSY;
                    end
                    WAIT_BUSY: if(tx_busy) state<=WAIT_DONE;
                    WAIT_DONE: if(!tx_busy) begin
                        if(tx_index==total_bytes-8'd1) begin
                            packet_done<=1'b1;
                            state<=FINISHED;
                        end else begin
                            if(tx_index>=8'd9) begin
                                if(fld_idx==4'd9) begin
                                    fld_idx<=4'd0;
                                    rec_idx<=rec_idx+4'd1;
                                end else begin
                                    fld_idx<=fld_idx+4'd1;
                                end
                            end
                            tx_index<=tx_index+8'd1;
                            state<=TX_PREP;
                        end
                    end
                    FINISHED: state<=COLLECT;
                    default: state<=COLLECT;
                endcase
            end
        end
    end
endmodule