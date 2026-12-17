`timescale 1ns / 1ps

module axis_vehicle_cnn_core #(
    parameter integer TILE_SIZE       = 160,
    parameter integer IN_WORDS        = 6400, // 25,600 pixels / 4 bytes per 32-bit beat
    parameter integer OUT_WORDS       = 32,   // 16 detections x 2 words (8 bytes each)
    parameter integer SCORE_THRESHOLD = 64,   // 64/255 (~0.25); filter higher in Python
    parameter WEIGHT_DIR              = "runs/vehicle_tile/int8",
    parameter SIGMOID_FILE            = "runs/vehicle_tile/int8/sigmoid_lut.hex"
)(
    input  logic        aclk,
    input  logic        aresetn,

    // AXI4-Stream Slave (from AXI DMA M_AXIS_MM2S)
    input  logic [31:0] s_axis_tdata,
    input  logic [3:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,

    // AXI4-Stream Master (to AXI DMA S_AXIS_S2MM)
    output logic [31:0] m_axis_tdata,
    output logic [3:0]  m_axis_tkeep,
    output logic        m_axis_tlast,
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready
);

    localparam logic [2:0] ST_RECV_TILE = 3'd0,
                           ST_CLEAR_DET = 3'd1,
                           ST_RUN_CNN   = 3'd2,
                           ST_RUN_DEC   = 3'd3,
                           ST_SEND_DETS = 3'd4;

    logic [2:0]  state;
    logic [12:0] in_word_cnt;
    logic [1:0]  unpack_sub;
    logic [31:0] word_shift;
    logic        unpack_active;

    logic [5:0]  clr_idx;
    logic [5:0]  out_word_cnt;
    logic [4:0]  det_count;

    // Reused CNN Core signals
    logic               cnn_start;
    logic               cnn_busy;
    logic               cnn_done;
    logic               logit_we;
    logic [13:0]        logit_addr;
    logic signed [7:0]  logit_data;

    // Head Logit BRAM (16,384 x 8-bit) bridging CNN output to Box Decoder
    (* ram_style = "block" *) logic signed [7:0] head_mem [0:16383];
    logic [13:0]        head_addr;
    logic signed [7:0]  head_data;

    always_ff @(posedge aclk) begin
        if (logit_we) begin
            head_mem[logit_addr] <= logit_data;
        end
        head_data <= head_mem[head_addr];
    end

    // Reused Box Decoder signals
    logic        dec_start;
    logic        box_valid;
    logic [7:0]  box_x1, box_y1, box_x2, box_y2;
    logic [2:0]  box_class;
    logic [7:0]  box_score;
    logic        dec_done;

    // 32-word detection packet buffer (16 boxes x 2 words)
    logic [31:0] det_mem [0:31];

    wire [14:0] frame_addr = {in_word_cnt[12:0], unpack_sub[1:0]};
    wire [7:0]  frame_data = word_shift[7:0];
    wire        frame_we   = unpack_active;

    assign s_axis_tready = (state == ST_RECV_TILE) && !unpack_active;

    assign m_axis_tvalid = (state == ST_SEND_DETS);
    assign m_axis_tdata  = det_mem[out_word_cnt[4:0]];
    assign m_axis_tkeep  = 4'hF;
    assign m_axis_tlast  = (state == ST_SEND_DETS) && (out_word_cnt == OUT_WORDS - 1);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state         <= ST_RECV_TILE;
            in_word_cnt   <= 13'd0;
            unpack_sub    <= 2'd0;
            word_shift    <= 32'd0;
            unpack_active <= 1'b0;
            clr_idx       <= 6'd0;
            out_word_cnt  <= 6'd0;
            det_count     <= 5'd0;
            cnn_start     <= 1'b0;
            dec_start     <= 1'b0;
        end else begin
            cnn_start <= 1'b0;
            dec_start <= 1'b0;

            case (state)
                ST_RECV_TILE: begin
                    if (!unpack_active) begin
                        if (s_axis_tvalid && s_axis_tready) begin
                            word_shift    <= s_axis_tdata;
                            unpack_sub    <= 2'd0;
                            unpack_active <= 1'b1;
                        end
                    end else begin
                        word_shift <= {8'd0, word_shift[31:8]};
                        if (unpack_sub == 2'd3) begin
                            unpack_active <= 1'b0;
                            if (in_word_cnt == IN_WORDS - 1) begin
                                in_word_cnt <= 13'd0;
                                clr_idx     <= 6'd0;
                                det_count   <= 5'd0;
                                state       <= ST_CLEAR_DET;
                            end else begin
                                in_word_cnt <= in_word_cnt + 13'd1;
                            end
                        end else begin
                            unpack_sub <= unpack_sub + 2'd1;
                        end
                    end
                end

                ST_CLEAR_DET: begin
                    det_mem[clr_idx[4:0]] <= 32'd0;
                    if (clr_idx == OUT_WORDS - 1) begin
                        cnn_start <= 1'b1;
                        state     <= ST_RUN_CNN;
                    end else begin
                        clr_idx <= clr_idx + 6'd1;
                    end
                end

                ST_RUN_CNN: begin
                    if (cnn_done) begin
                        dec_start <= 1'b1;
                        state     <= ST_RUN_DEC;
                    end
                end

                ST_RUN_DEC: begin
                    if (box_valid && (det_count < 5'd16)) begin
                        det_mem[{det_count[3:0], 1'b0}] <= {box_y2, box_x2, box_y1, box_x1};
                        det_mem[{det_count[3:0], 1'b1}] <= {16'd0, 5'd0, box_class, box_score};
                        det_count <= det_count + 5'd1;
                    end
                    if (dec_done) begin
                        out_word_cnt <= 6'd0;
                        state        <= ST_SEND_DETS;
                    end
                end

                ST_SEND_DETS: begin
                    if (m_axis_tvalid && m_axis_tready) begin
                        if (out_word_cnt == OUT_WORDS - 1) begin
                            out_word_cnt <= 6'd0;
                            state        <= ST_RECV_TILE;
                        end else begin
                            out_word_cnt <= out_word_cnt + 6'd1;
                        end
                    end
                end

                default: state <= ST_RECV_TILE;
            endcase
        end
    end

    vehicle_tile_detector_core #(
        .TILE_SIZE  (TILE_SIZE),
        .WEIGHT_DIR (WEIGHT_DIR)
    ) u_detector_core (
        .clk              (aclk),
        .resetn           (aresetn),
        .start            (cnn_start),
        .start_bank       (1'b0),
        .frame_we         (frame_we),
        .frame_write_bank (1'b0),
        .frame_addr       (frame_addr),
        .frame_data       (frame_data),
        .busy             (cnn_busy),
        .done             (cnn_done),
        .logit_we         (logit_we),
        .logit_addr       (logit_addr),
        .logit_data       (logit_data)
    );

    vehicle_tile_box_decoder #(
        .TILE_SIZE       (TILE_SIZE),
        .SCORE_THRESHOLD (SCORE_THRESHOLD),
        .SIGMOID_FILE    (SIGMOID_FILE)
    ) u_box_decoder (
        .clk       (aclk),
        .resetn    (aresetn),
        .start     (dec_start),
        .head_addr (head_addr),
        .head_data (head_data),
        .box_valid (box_valid),
        .box_x1    (box_x1),
        .box_y1    (box_y1),
        .box_x2    (box_x2),
        .box_y2    (box_y2),
        .box_class (box_class),
        .box_score (box_score),
        .done      (dec_done)
    );

endmodule