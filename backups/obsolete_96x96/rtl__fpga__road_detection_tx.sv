`timescale 1ns / 1ps

// Buffers up to 16 FPGA-decoded boxes and sends a compact DET1 UART packet.
// Packet: magic[4], sequence LE[2], count[1], N records of six bytes,
// CRC16/CCITT-FALSE LE over all preceding packet bytes.
module road_detection_tx #(
    parameter integer CLK_FREQ_HZ=100_000_000,
    parameter integer BAUD_RATE=115_200,
    parameter integer MAX_BOXES=16
)(
    input logic clk,
    input logic resetn,
    input logic clear,
    input logic [15:0] frame_sequence,
    input logic box_valid,
    input logic [6:0] x1,y1,x2,y2,
    input logic [2:0] class_id,
    input logic [7:0] score,
    input logic decode_done,
    output logic [4:0] result_count,
    output logic packet_done,
    output logic uart_tx
);
    localparam logic [2:0] COLLECT=0, TX_START=1, WAIT_BUSY=2, WAIT_DONE=3, FINISHED=4;
    logic [2:0] state;
    logic [6:0] bx1[0:MAX_BOXES-1],by1[0:MAX_BOXES-1],bx2[0:MAX_BOXES-1],by2[0:MAX_BOXES-1];
    logic [2:0] bclass[0:MAX_BOXES-1];
    logic [7:0] bscore[0:MAX_BOXES-1];
    logic [15:0] seq_latched, crc;
    logic [7:0] tx_index, tx_data;
    logic tx_start, tx_busy;
    logic [7:0] total_bytes;
    integer insert_position;
    integer scan_index;

    // Keep the strongest MAX_BOXES candidates so later rows do not get
    // discarded just because the decoder scans the image from left to right.
    always_comb begin
        insert_position = MAX_BOXES;
        for (scan_index=0; scan_index<MAX_BOXES; scan_index=scan_index+1) begin
            if (scan_index < result_count && insert_position == MAX_BOXES && score > bscore[scan_index])
                insert_position = scan_index;
        end
        if (result_count < MAX_BOXES && insert_position == MAX_BOXES)
            insert_position = result_count;
    end

    function automatic logic [15:0] crc16_byte(input logic [15:0] c_in, input logic [7:0] value);
        logic [15:0] c;
        integer j;
        begin
            c=c_in ^ {value,8'h00};
            for(j=0;j<8;j=j+1) c=c[15] ? ((c<<1)^16'h1021) : (c<<1);
            crc16_byte=c;
        end
    endfunction

    function automatic logic [7:0] packet_byte(input logic [7:0] index);
        integer record_index, field_index;
        begin
            case(index)
                0: packet_byte=8'h44; 1: packet_byte=8'h45; 2: packet_byte=8'h54; 3: packet_byte=8'h31;
                4: packet_byte=seq_latched[7:0]; 5: packet_byte=seq_latched[15:8];
                6: packet_byte={3'b000,result_count};
                default: begin
                    if (index < total_bytes-2) begin
                        record_index=(index-7)/6;
                        field_index=(index-7)%6;
                        case(field_index)
                            0: packet_byte={5'd0,bclass[record_index]};
                            1: packet_byte=bscore[record_index];
                            2: packet_byte={1'b0,bx1[record_index]};
                            3: packet_byte={1'b0,by1[record_index]};
                            4: packet_byte={1'b0,bx2[record_index]};
                            default: packet_byte={1'b0,by2[record_index]};
                        endcase
                    end else if (index == total_bytes-2) packet_byte=crc[7:0];
                    else packet_byte=crc[15:8];
                end
            endcase
        end
    endfunction

    uart_tx_byte #(.CLK_FREQ_HZ(CLK_FREQ_HZ),.BAUD_RATE(BAUD_RATE)) tx_inst (
        .clk(clk),.resetn(resetn),.start(tx_start),.data(tx_data),.tx(uart_tx),.busy(tx_busy)
    );

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state<=COLLECT; result_count<=0; packet_done<=0; seq_latched<=0; crc<=16'hFFFF;
            tx_index<=0; tx_data<=0; tx_start<=0; total_bytes<=9;
        end else begin
            packet_done<=0;
            tx_start<=0;
            if (clear) begin
                result_count<=0;
                seq_latched<=frame_sequence;
                crc<=16'hFFFF;
                state<=COLLECT;
            end else begin
                if (box_valid && insert_position < MAX_BOXES) begin
                    for (integer j=MAX_BOXES-1; j>0; j=j-1) begin
                        if (j > insert_position && j <= result_count) begin
                            bx1[j]<=bx1[j-1]; by1[j]<=by1[j-1]; bx2[j]<=bx2[j-1]; by2[j]<=by2[j-1];
                            bclass[j]<=bclass[j-1]; bscore[j]<=bscore[j-1];
                        end
                    end
                    bx1[insert_position]<=x1; by1[insert_position]<=y1; bx2[insert_position]<=x2; by2[insert_position]<=y2;
                    bclass[insert_position]<=class_id; bscore[insert_position]<=score;
                    if (result_count < MAX_BOXES) result_count<=result_count+1'b1;
                end
                case(state)
                    COLLECT: if (decode_done) begin
                        total_bytes<=9 + (result_count + ((box_valid && insert_position < MAX_BOXES && result_count < MAX_BOXES) ? 1 : 0))*6;
                        tx_index<=0;
                        crc<=16'hFFFF;
                        state<=TX_START;
                    end
                    TX_START: if (!tx_busy) begin
                        tx_data<=packet_byte(tx_index);
                        tx_start<=1;
                        if (tx_index < total_bytes-2) crc<=crc16_byte(crc,packet_byte(tx_index));
                        state<=WAIT_BUSY;
                    end
                    WAIT_BUSY: if (tx_busy) state<=WAIT_DONE;
                    WAIT_DONE: if (!tx_busy) begin
                        if (tx_index == total_bytes-1) begin packet_done<=1; state<=FINISHED; end
                        else begin tx_index<=tx_index+1'b1; state<=TX_START; end
                    end
                    FINISHED: state<=COLLECT;
                    default: state<=COLLECT;
                endcase
            end
        end
    end
endmodule
