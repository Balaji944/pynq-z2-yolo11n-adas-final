`timescale 1ns / 1ps

module rgb_yolo256_accel #(
    parameter integer SCORE_THRESHOLD = 76, // 76/255 (~0.30) hardware pre-filter
    parameter WEIGHT_FILE  = "runs/rgb_yolo256/int8/all_weights_32b.hex",
    parameter BIAS_FILE    = "runs/rgb_yolo256/int8/all_bias_32b.hex",
    parameter REQUANT_FILE = "runs/rgb_yolo256/int8/all_requant_32b.hex",
    parameter SIGMOID_FILE = "runs/rgb_yolo256/int8/sigmoid_lut.hex"
)(
    input  logic        aclk,
    input  logic        aresetn,

    // AXI4-Stream Slave (from AXI DMA M_AXIS_MM2S: 65,536 words = 256x256 RGB)
    input  logic [31:0] s_axis_tdata,
    input  logic [3:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,

    // AXI4-Stream Master (to AXI DMA S_AXIS_S2MM: 64 words = 32 candidate boxes)
    output logic [31:0] m_axis_tdata,
    output logic [3:0]  m_axis_tkeep,
    output logic        m_axis_tlast,
    output logic        m_axis_tvalid,
    input  logic        m_axis_tready,

    // Custom-0 (0x0B) RISC-V Coprocessor Interface
    input  logic        cmd_valid,
    input  logic [2:0]  cmd_funct3,
    input  logic [31:0] cmd_rs1,
    input  logic [31:0] cmd_rs2,
    output logic [31:0] cmd_rd,
    output logic        cmd_ready
);

    // On-chip Block RAMs (XC7Z020 has 140 BRAM36 blocks = 630 KB)
    (* ram_style = "block" *) logic [23:0] rgb_mem     [0:65535]; // 48 BRAM36
    (* ram_style = "block" *) logic [31:0] fmap_a      [0:16383]; // 16 BRAM36 (4 ch/word)
    (* ram_style = "block" *) logic [31:0] fmap_b      [0:16383]; // 16 BRAM36 (4 ch/word)
    (* ram_style = "block" *) logic [31:0] head_mem    [0:1279];  //  2 BRAM36 (16x16x20 bytes)
    (* ram_style = "block" *) logic [31:0] weight_mem  [0:24575]; // 24 BRAM36 (4 weights/word)
    logic signed [31:0] bias_mem    [0:255];
    logic        [31:0] requant_mem [0:255];
    logic        [7:0]  sigmoid_lut [0:255];
    logic        [31:0] det_mem     [0:63];

    initial begin
        $readmemh(WEIGHT_FILE,  weight_mem);
        $readmemh(BIAS_FILE,    bias_mem);
        $readmemh(REQUANT_FILE, requant_mem);
        $readmemh(SIGMOID_FILE, sigmoid_lut);
    end

    // Frame RX FSM
    logic        rx_active;
    logic        frame_ready;
    logic [15:0] rx_addr;

    assign s_axis_tready = rx_active;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            rx_active   <= 1'b1;
            frame_ready <= 1'b0;
            rx_addr     <= 16'd0;
        end else begin
            if (cmd_valid && cmd_ready && cmd_funct3 == 3'd0) begin
                frame_ready <= 1'b0;
            end
            if (rx_active && s_axis_tvalid) begin
                rgb_mem[rx_addr] <= s_axis_tdata[23:0];
                if (rx_addr == 16'd65535 || s_axis_tlast) begin
                    rx_addr     <= 16'd0;
                    rx_active   <= 1'b0;
                    frame_ready <= 1'b1;
                end else begin
                    rx_addr <= rx_addr + 16'd1;
                end
            end else if (!rx_active && cmd_valid && cmd_ready && cmd_funct3 == 3'd3) begin
                rx_active <= 1'b1;
            end
        end
    end

    // Layer Configuration Registers (set by custom instruction funct3=1)
    logic [7:0]  cfg_cout, cfg_cin;
    logic [8:0]  cfg_inhw;
    logic [1:0]  cfg_stride, cfg_src, cfg_dst;
    logic        cfg_pool, cfg_relu;
    logic [15:0] cfg_woff, cfg_boff;

    wire [8:0] conv_outhw = (cfg_stride == 2'd2) ? (cfg_inhw >> 1) : cfg_inhw;
    wire [8:0] final_outhw = cfg_pool ? (conv_outhw >> 1) : conv_outhw;
    wire [5:0] cin_groups  = (cfg_cin <= 8'd4) ? 6'd1 : (cfg_cin[7:2]);
    wire [5:0] cout_groups = (cfg_cout + 8'd3) >> 2;

    // Layer Execution FSM (triggered by custom instruction funct3=2)
    localparam logic [2:0] L_IDLE   = 3'd0,
                           L_INIT   = 3'd1,
                           L_RD_REQ = 3'd2,
                           L_MAC    = 3'd3,
                           L_QUANT  = 3'd4,
                           L_DONE   = 3'd5;

    logic [2:0]  lstate;
    logic [8:0]  oy, ox;
    logic [7:0]  oc;
    logic [1:0]  py, px;
    logic [1:0]  ky, kx;
    logic [5:0]  icg;
    logic signed [31:0] acc;
    logic signed [7:0]  pool_max;
    logic [31:0]        pack4_reg;

    // Synchronous BRAM read addresses
    wire [8:0] cur_cy = cfg_pool ? ({oy[7:0], py[0]}) : oy;
    wire [8:0] cur_cx = cfg_pool ? ({ox[7:0], px[0]}) : ox;
    wire signed [9:0] iy_s = $signed({1'b0, cur_cy}) * $signed({8'd0, cfg_stride}) + $signed({8'd0, ky}) - 10'sd1;
    wire signed [9:0] ix_s = $signed({1'b0, cur_cx}) * $signed({8'd0, cfg_stride}) + $signed({8'd0, kx}) - 10'sd1;
    wire pad_zero = (iy_s < 10'sd0) || (iy_s >= $signed({1'b0, cfg_inhw})) || (ix_s < 10'sd0) || (ix_s >= $signed({1'b0, cfg_inhw}));

    wire [15:0] rgb_rd_addr  = {iy_s[7:0], ix_s[7:0]};
    wire [15:0] fmap_pix_idx = (iy_s[7:0] * cfg_inhw[7:0]) + ix_s[7:0];
    wire [13:0] fmap_rd_addr = (fmap_pix_idx * cin_groups) + icg;
    wire [14:0] w_rd_addr    = cfg_woff[14:0] + (((oc * cin_groups + icg) * 9) + (ky * 3) + kx);

    logic [23:0] rgb_q;
    logic [31:0] fmap_a_q, fmap_b_q, w_q;
    logic        pad_zero_d;

    always_ff @(posedge aclk) begin
        rgb_q      <= rgb_mem[rgb_rd_addr];
        fmap_a_q   <= fmap_a[fmap_rd_addr];
        fmap_b_q   <= fmap_b[fmap_rd_addr];
        w_q        <= weight_mem[w_rd_addr];
        pad_zero_d <= pad_zero;
    end

    wire [31:0] act_word = pad_zero_d ? 32'd0 :
                           (cfg_src == 2'd0) ? {8'd0, 1'b0, rgb_q[23:17], 1'b0, rgb_q[15:9], 1'b0, rgb_q[7:1]} :
                           (cfg_src == 2'd1) ? fmap_a_q : fmap_b_q;

    // 4-lane INT8 dot product (synthesizes into DSP48E1 slices)
    wire signed [15:0] m0 = $signed(act_word[7:0])   * $signed(w_q[7:0]);
    wire signed [15:0] m1 = $signed(act_word[15:8])  * $signed(w_q[15:8]);
    wire signed [15:0] m2 = $signed(act_word[23:16]) * $signed(w_q[23:16]);
    wire signed [15:0] m3 = $signed(act_word[31:24]) * $signed(w_q[31:24]);
    wire signed [17:0] dot4 = m0 + m1 + m2 + m3;

    // Q24 requantization
    wire [7:0]         b_idx    = cfg_boff[7:0] + oc;
    wire signed [31:0] mult_s   = $signed({1'b0, requant_mem[b_idx][30:0]});
    wire signed [63:0] prod64   = acc * mult_s;
    wire signed [39:0] shift24  = prod64[63:24];
    wire signed [7:0]  q_relu   = (shift24 <= 40'sd0) ? 8'sd0 : (shift24 >= 40'sd127) ? 8'sd127 : shift24[7:0];
    wire signed [7:0]  q_lin    = (shift24 <= -40'sd128) ? -8'sd128 : (shift24 >= 40'sd127) ? 8'sd127 : shift24[7:0];
    wire signed [7:0]  q_out    = cfg_relu ? q_relu : q_lin;

    wire [13:0] dst_word_addr = ((oy * final_outhw + ox) * cout_groups) + oc[7:2];

    // Box Decoder + AXI4-Stream TX FSM (triggered by custom instruction funct3=3)
    localparam logic [2:0] D_IDLE  = 3'd0,
                           D_CLR   = 3'd1,
                           D_SCAN  = 3'd2,
                           D_READ  = 3'd3,
                           D_EVAL  = 3'd4,
                           D_TX    = 3'd5,
                           D_DONE  = 3'd6;

    logic [2:0]  dstate;
    logic [5:0]  d_idx;
    logic [4:0]  d_gy, d_gx;
    logic [1:0]  d_anc;
    logic [2:0]  d_sub;
    logic [7:0]  h_bytes [0:19];
    logic [31:0] h_rd_word;
    logic [5:0]  det_boxes;

    wire [10:0] head_scan_addr = ({d_gy[3:0], d_gx[3:0]} * 11'd5) + {8'd0, d_sub};

    always_ff @(posedge aclk) begin
        h_rd_word <= head_mem[head_scan_addr];
    end

    // Anchor lookup (2*aw, 2*ah in 256px space)
    wire [8:0] two_aw = (d_anc == 2'd0) ? 9'd24 : (d_anc == 2'd1) ? 9'd68 : 9'd176;
    wire [8:0] two_ah = (d_anc == 2'd0) ? 9'd24 : (d_anc == 2'd1) ? 9'd52 : 9'd124;

    wire [4:0] a_base = (d_anc == 2'd0) ? 5'd0 : (d_anc == 2'd1) ? 5'd6 : 5'd12;
    wire [7:0] sig_tx  = sigmoid_lut[h_bytes[a_base + 5'd0]];
    wire [7:0] sig_ty  = sigmoid_lut[h_bytes[a_base + 5'd1]];
    wire [7:0] sig_tw  = sigmoid_lut[h_bytes[a_base + 5'd2]];
    wire [7:0] sig_th  = sigmoid_lut[h_bytes[a_base + 5'd3]];
    wire [7:0] sig_obj = sigmoid_lut[h_bytes[a_base + 5'd4]];
    wire [7:0] sig_cls = sigmoid_lut[h_bytes[a_base + 5'd5]];
    wire [15:0] score16 = sig_obj * sig_cls;
    wire [7:0]  score8  = score16[15:8];

    wire [8:0] cx9 = {d_gx[3:0], 4'd0} + {5'd0, sig_tx[7:4]};
    wire [8:0] cy9 = {d_gy[3:0], 4'd0} + {5'd0, sig_ty[7:4]};
    wire [16:0] bw17 = two_aw * sig_tw;
    wire [16:0] bh17 = two_ah * sig_th;
    wire [7:0] half_w = bw17[16:9];
    wire [7:0] half_h = bh17[16:9];

    wire [7:0] bx1 = (cx9 > {1'b0, half_w}) ? (cx9[7:0] - half_w) : 8'd0;
    wire [7:0] by1 = (cy9 > {1'b0, half_h}) ? (cy9[7:0] - half_h) : 8'd0;
    wire [8:0] bx2_9 = cx9 + {1'b0, half_w};
    wire [8:0] by2_9 = cy9 + {1'b0, half_h};
    wire [7:0] bx2 = (bx2_9 > 9'd255) ? 8'd255 : bx2_9[7:0];
    wire [7:0] by2 = (by2_9 > 9'd255) ? 8'd255 : by2_9[7:0];

    assign m_axis_tvalid = (dstate == D_TX);
    assign m_axis_tdata  = det_mem[d_idx];
    assign m_axis_tkeep  = 4'hF;
    assign m_axis_tlast  = (dstate == D_TX) && (d_idx == 6'd63);

    // Custom instruction handshake
    always_comb begin
        cmd_ready = 1'b1;
        cmd_rd    = 32'd0;
        if (cmd_valid) begin
            case (cmd_funct3)
                3'd0: begin
                    cmd_ready = frame_ready;
                    cmd_rd    = 32'd1;
                end
                3'd1: cmd_ready = 1'b1;
                3'd2: cmd_ready = (lstate == L_DONE);
                3'd3: begin
                    cmd_ready = (dstate == D_DONE);
                    cmd_rd    = {26'd0, det_boxes};
                end
                default: cmd_ready = 1'b1;
            endcase
        end
    end

    // Main sequential controller
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            cfg_cout <= 8'd16; cfg_cin <= 8'd3; cfg_inhw <= 9'd256;
            cfg_stride <= 2'd2; cfg_pool <= 1'b1; cfg_relu <= 1'b1;
            cfg_src <= 2'd0; cfg_dst <= 2'd1; cfg_woff <= 16'd0; cfg_boff <= 16'd0;
            lstate <= L_IDLE;
            oy <= 9'd0; ox <= 9'd0; oc <= 8'd0; py <= 2'd0; px <= 2'd0;
            ky <= 2'd0; kx <= 2'd0; icg <= 6'd0; acc <= 32'sd0; pool_max <= 8'sd0; pack4_reg <= 32'd0;
            dstate <= D_IDLE;
            d_idx <= 6'd0; d_gy <= 5'd0; d_gx <= 5'd0; d_anc <= 2'd0; d_sub <= 3'd0; det_boxes <= 6'd0;
        end else begin
            // Latch layer configuration (funct3=1)
            if (cmd_valid && cmd_ready && cmd_funct3 == 3'd1) begin
                cfg_cout   <= cmd_rs1[31:24];
                cfg_cin    <= cmd_rs1[23:16];
                cfg_inhw   <= (cmd_rs1[15:8] == 8'd255) ? 9'd256 : {1'b0, cmd_rs1[15:8]};
                cfg_dst    <= cmd_rs1[7:6];
                cfg_src    <= cmd_rs1[5:4];
                cfg_relu   <= cmd_rs1[3];
                cfg_pool   <= cmd_rs1[2];
                cfg_stride <= cmd_rs1[1:0];
                cfg_boff   <= cmd_rs2[31:16];
                cfg_woff   <= cmd_rs2[15:0];
            end

            // Convolution + Pool + Quantize FSM (funct3=2)
            case (lstate)
                L_IDLE: begin
                    if (cmd_valid && cmd_funct3 == 3'd2) begin
                        oy <= 9'd0; ox <= 9'd0; oc <= 8'd0;
                        py <= 2'd0; px <= 2'd0;
                        lstate <= L_INIT;
                    end
                end
                L_INIT: begin
                    ky <= 2'd0; kx <= 2'd0; icg <= 6'd0;
                    acc <= bias_mem[b_idx];
                    if (py == 2'd0 && px == 2'd0)
                        pool_max <= 8'sd0;
                    lstate <= L_RD_REQ;
                end
                L_RD_REQ: begin
                    lstate <= L_MAC;
                end
                L_MAC: begin
                    acc <= acc + {{14{dot4[17]}}, dot4};
                    if (icg + 6'd1 < cin_groups) begin
                        icg <= icg + 6'd1;
                        lstate <= L_RD_REQ;
                    end else begin
                        icg <= 6'd0;
                        if (kx < 2'd2) begin
                            kx <= kx + 2'd1;
                            lstate <= L_RD_REQ;
                        end else begin
                            kx <= 2'd0;
                            if (ky < 2'd2) begin
                                ky <= ky + 2'd1;
                                lstate <= L_RD_REQ;
                            end else begin
                                lstate <= L_QUANT;
                            end
                        end
                    end
                end
                L_QUANT: begin
                    automatic logic signed [7:0] val_sel = cfg_pool ? ((q_out > pool_max) ? q_out : pool_max) : q_out;
                    if (cfg_pool && !(py == 2'd1 && px == 2'd1)) begin
                        pool_max <= val_sel;
                        if (px == 2'd0) px <= 2'd1;
                        else begin px <= 2'd0; py <= 2'd1; end
                        lstate <= L_INIT;
                    end else begin
                        py <= 2'd0; px <= 2'd0;
                        pack4_reg[oc[1:0]*8 +: 8] <= val_sel;
                        if (oc[1:0] == 2'd3 || (oc + 8'd1 == cfg_cout)) begin
                            automatic logic [31:0] wr_word = pack4_reg;
                            wr_word[oc[1:0]*8 +: 8] = val_sel;
                            if (cfg_dst == 2'd1)      fmap_a[dst_word_addr]   <= wr_word;
                            else if (cfg_dst == 2'd2) fmap_b[dst_word_addr]   <= wr_word;
                            else if (cfg_dst == 2'd3) head_mem[dst_word_addr[10:0]] <= wr_word;
                        end

                        if (oc + 8'd1 < cfg_cout) begin
                            oc <= oc + 8'd1;
                            lstate <= L_INIT;
                        end else begin
                            oc <= 8'd0;
                            if (ox + 9'd1 < final_outhw) begin
                                ox <= ox + 9'd1;
                                lstate <= L_INIT;
                            end else begin
                                ox <= 9'd0;
                                if (oy + 9'd1 < final_outhw) begin
                                    oy <= oy + 9'd1;
                                    lstate <= L_INIT;
                                end else begin
                                    lstate <= L_DONE;
                                end
                            end
                        end
                    end
                end
                L_DONE: lstate <= L_IDLE;
                default: lstate <= L_IDLE;
            endcase

            // Box Decoder & DMA TX FSM (funct3=3)
            case (dstate)
                D_IDLE: begin
                    if (cmd_valid && cmd_funct3 == 3'd3) begin
                        d_idx <= 6'd0;
                        det_boxes <= 6'd0;
                        dstate <= D_CLR;
                    end
                end
                D_CLR: begin
                    det_mem[d_idx] <= 32'd0;
                    if (d_idx == 6'd63) begin
                        d_gy <= 5'd0; d_gx <= 5'd0; d_sub <= 3'd0;
                        dstate <= D_SCAN;
                    end else begin
                        d_idx <= d_idx + 6'd1;
                    end
                end
                D_SCAN: dstate <= D_READ;
                D_READ: begin
                    h_bytes[{d_sub, 2'd0}] <= h_rd_word[7:0];
                    h_bytes[{d_sub, 2'd1}] <= h_rd_word[15:8];
                    h_bytes[{d_sub, 2'd2}] <= h_rd_word[23:16];
                    h_bytes[{d_sub, 2'd3}] <= h_rd_word[31:24];
                    if (d_sub == 3'd4) begin
                        d_sub <= 3'd0;
                        d_anc <= 2'd0;
                        dstate <= D_EVAL;
                    end else begin
                        d_sub <= d_sub + 3'd1;
                        dstate <= D_SCAN;
                    end
                end
                D_EVAL: begin
                    if (score8 >= SCORE_THRESHOLD && det_boxes < 6'd32) begin
                        det_mem[{det_boxes[4:0], 1'b0}] <= {by2, bx2, by1, bx1};
                        det_mem[{det_boxes[4:0], 1'b1}] <= {24'd0, score8};
                        det_boxes <= det_boxes + 6'd1;
                    end
                    if (d_anc < 2'd2) begin
                        d_anc <= d_anc + 2'd1;
                    end else begin
                        d_anc <= 2'd0;
                        if (d_gx < 5'd15) begin
                            d_gx <= d_gx + 5'd1;
                            dstate <= D_SCAN;
                        end else begin
                            d_gx <= 5'd0;
                            if (d_gy < 5'd15) begin
                                d_gy <= d_gy + 5'd1;
                                dstate <= D_SCAN;
                            end else begin
                                d_idx <= 6'd0;
                                dstate <= D_TX;
                            end
                        end
                    end
                end
                D_TX: begin
                    if (m_axis_tvalid && m_axis_tready) begin
                        if (d_idx == 6'd63) begin
                            d_idx <= 6'd0;
                            dstate <= D_DONE;
                        end else begin
                            d_idx <= d_idx + 6'd1;
                        end
                    end
                end
                D_DONE: dstate <= D_IDLE;
                default: dstate <= D_IDLE;
            endcase
        end
    end

endmodule
