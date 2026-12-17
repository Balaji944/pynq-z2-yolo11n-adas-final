`timescale 1ns / 1ps

module yolo_conv_accel (
    input  logic        aclk,
    input  logic        aresetn,

    // AXI4-Stream Slave (from AXI DMA M_AXIS_MM2S: Header + Input + Weights + Bias + Requant + SiLU LUT)
    input  logic [31:0] s_axis_tdata,
    input  logic [3:0]  s_axis_tkeep,
    input  logic        s_axis_tlast,
    input  logic        s_axis_tvalid,
    output logic        s_axis_tready,

    // AXI4-Stream Master (to AXI DMA S_AXIS_S2MM: Quantized INT8 Output Feature Map)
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

    // Block RAM buffers (54 BRAM36 total out of 140 on XC7Z020)
    (* ram_style = "block" *) logic [31:0] in_mem   [0:8191];   // 32 KB INT8 input tile
    (* ram_style = "block" *) logic [31:0] w_mem    [0:36863];  // 144 KB INT8 weights
    (* ram_style = "block" *) logic [31:0] out_mem  [0:8191];   // 32 KB INT8 output tile
    logic signed [31:0] bias_mem [0:255];
    logic        [31:0] req_mem  [0:255];
    logic        [7:0]  silu_lut [0:255];

    // Packet RX FSM
    localparam logic [2:0] RX_HDR  = 3'd0,
                           RX_IN   = 3'd1,
                           RX_W    = 3'd2,
                           RX_BIAS = 3'd3,
                           RX_REQ  = 3'd4,
                           RX_LUT  = 3'd5,
                           RX_DONE = 3'd6;

    logic [2:0]  rx_state;
    logic [15:0] rx_cnt;
    logic [7:0]  cfg_hin, cfg_win, cfg_cin, cfg_cout;
    logic        cfg_silu, cfg_k3, cfg_stride2;
    logic [15:0] in_words, w_words;

    assign s_axis_tready = (rx_state != RX_DONE);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            rx_state    <= RX_HDR;
            rx_cnt      <= 16'd0;
            cfg_hin     <= 8'd0; cfg_win <= 8'd0; cfg_cin <= 8'd0; cfg_cout <= 8'd0;
            cfg_silu    <= 1'b1; cfg_k3 <= 1'b1; cfg_stride2 <= 1'b0;
            in_words    <= 16'd0; w_words <= 16'd0;
        end else begin
            if (rx_state == RX_DONE && cmd_valid && cmd_ready && cmd_funct3 == 3'd3) begin
                rx_state <= RX_HDR;
                rx_cnt   <= 16'd0;
            end else if (s_axis_tvalid && s_axis_tready) begin
                case (rx_state)
                    RX_HDR: begin
                        if (rx_cnt == 16'd0) begin
                            cfg_hin  <= s_axis_tdata[31:24];
                            cfg_win  <= s_axis_tdata[23:16];
                            cfg_cin  <= s_axis_tdata[15:8];
                            cfg_cout <= s_axis_tdata[7:0];
                            rx_cnt   <= 16'd1;
                        end else if (rx_cnt == 16'd1) begin
                            cfg_silu    <= s_axis_tdata[15];
                            cfg_k3      <= s_axis_tdata[14];
                            cfg_stride2 <= s_axis_tdata[13];
                            rx_cnt      <= 16'd2;
                        end else if (rx_cnt == 16'd2) begin
                            in_words <= s_axis_tdata[17:2];
                            rx_cnt   <= 16'd3;
                        end else begin
                            w_words  <= s_axis_tdata[17:2];
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_IN;
                        end
                    end
                    RX_IN: begin
                        in_mem[rx_cnt[12:0]] <= s_axis_tdata;
                        if (rx_cnt + 16'd1 >= in_words) begin
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_W;
                        end else begin
                            rx_cnt <= rx_cnt + 16'd1;
                        end
                    end
                    RX_W: begin
                        w_mem[rx_cnt] <= s_axis_tdata;
                        if (rx_cnt + 16'd1 >= w_words) begin
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_BIAS;
                        end else begin
                            rx_cnt <= rx_cnt + 16'd1;
                        end
                    end
                    RX_BIAS: begin
                        bias_mem[rx_cnt[7:0]] <= $signed(s_axis_tdata);
                        if (rx_cnt[7:0] + 8'd1 >= cfg_cout) begin
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_REQ;
                        end else begin
                            rx_cnt <= rx_cnt + 16'd1;
                        end
                    end
                    RX_REQ: begin
                        req_mem[rx_cnt[7:0]] <= s_axis_tdata;
                        if (rx_cnt[7:0] + 8'd1 >= cfg_cout) begin
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_LUT;
                        end else begin
                            rx_cnt <= rx_cnt + 16'd1;
                        end
                    end
                    RX_LUT: begin
                        silu_lut[{rx_cnt[5:0], 2'd0}] <= s_axis_tdata[7:0];
                        silu_lut[{rx_cnt[5:0], 2'd1}] <= s_axis_tdata[15:8];
                        silu_lut[{rx_cnt[5:0], 2'd2}] <= s_axis_tdata[23:16];
                        silu_lut[{rx_cnt[5:0], 2'd3}] <= s_axis_tdata[31:24];
                        if (rx_cnt == 16'd63 || s_axis_tlast) begin
                            rx_cnt   <= 16'd0;
                            rx_state <= RX_DONE;
                        end else begin
                            rx_cnt <= rx_cnt + 16'd1;
                        end
                    end
                    default: ;
                endcase
            end
        end
    end

    // Convolution Compute Engine (triggered by custom instruction funct3=2)
    wire [7:0]  out_h      = cfg_stride2 ? (cfg_hin >> 1) : cfg_hin;
    wire [7:0]  out_w      = cfg_stride2 ? (cfg_win >> 1) : cfg_win;
    wire [5:0]  cin_groups = (cfg_cin + 8'd3) >> 2;
    wire [5:0]  cout_groups= (cfg_cout + 8'd3) >> 2;
    wire [3:0]  k_taps     = cfg_k3 ? 4'd9 : 4'd1;
    logic [15:0] out_words;

    localparam logic [3:0] C_IDLE    = 4'd0,
                           C_INIT    = 4'd1,
                           C_ADDR1   = 4'd2,
                           C_ADDR2   = 4'd3,
                           C_ADDR3   = 4'd4,
                           C_RD_REQ  = 4'd5,
                           C_MUL     = 4'd6,
                           C_MAC     = 4'd7,
                           C_QUANT   = 4'd8,
                           C_QUANT2  = 4'd9,
                           C_QUANT2B = 4'd10,
                           C_QUANT3  = 4'd11,
                           C_QUANT4  = 4'd12,
                           C_DONE    = 4'd13;

    logic [3:0] cstate;
    logic signed [31:0] mult_s_q;
    logic signed [63:0] prod64_mid_q;
    logic signed [63:0] prod64_q;
    logic        [7:0]  q_act_q;
    logic        [15:0] dst_row_q;
    (* keep = "true" *) logic [12:0] dst_addr_q;
    logic [7:0] oy, ox, oc;
    logic [1:0] ky, kx;
    logic [5:0] icg;
    logic signed [31:0] acc;
    logic [31:0] pack4_reg;

    wire [8:0] base_y = cfg_stride2 ? {oy, 1'b0} : {1'b0, oy};
    wire [8:0] base_x = cfg_stride2 ? {ox, 1'b0} : {1'b0, ox};
    wire signed [9:0] iy_s = cfg_k3 ? ($signed({1'b0, base_y}) + $signed({8'd0, ky}) - 10'sd1) : $signed({1'b0, base_y});
    wire signed [9:0] ix_s = cfg_k3 ? ($signed({1'b0, base_x}) + $signed({8'd0, kx}) - 10'sd1) : $signed({1'b0, base_x});
    wire pad_zero = (iy_s < 10'sd0) || (iy_s >= $signed({2'd0, cfg_hin})) || (ix_s < 10'sd0) || (ix_s >= $signed({2'd0, cfg_win}));
    wire [3:0]  tap_idx  = cfg_k3 ? ((ky * 4'd3) + kx) : 4'd0;

    (* dont_touch = "true" *) logic [15:0] in_pix_q;
    logic               pad_zero_1, pad_zero_2;
    (* dont_touch = "true" *) logic [13:0] oc_cin_q;
    logic        [3:0]  tap_idx_q;
    (* dont_touch = "true" *) logic [12:0] in_rd_addr_pipe;
    (* dont_touch = "true" *) logic [15:0] w_rd_addr_pipe;
    logic        [12:0] in_rd_addr_q;
    logic        [15:0] w_rd_addr_q;
    logic               pad_zero_q;
    logic        [15:0] out_hw_q;
    logic [31:0] in_q, w_q;
    logic        pad_zero_d;
    logic signed [15:0] m0_q, m1_q, m2_q, m3_q;

    always_ff @(posedge aclk) begin
        in_q        <= in_mem[in_rd_addr_q];
        w_q         <= w_mem[w_rd_addr_q];
        pad_zero_d  <= pad_zero_q;
        out_hw_q    <= out_h * out_w;
        out_words   <= out_hw_q * cout_groups;
    end

    wire [31:0] act_w = pad_zero_d ? 32'd0 : in_q;
    wire signed [15:0] m0 = $signed(act_w[7:0])   * $signed(w_q[7:0]);
    wire signed [15:0] m1 = $signed(act_w[15:8])  * $signed(w_q[15:8]);
    wire signed [15:0] m2 = $signed(act_w[23:16]) * $signed(w_q[23:16]);
    wire signed [15:0] m3 = $signed(act_w[31:24]) * $signed(w_q[31:24]);
    wire signed [17:0] dot4_q = m0_q + m1_q + m2_q + m3_q;

    wire signed [39:0] shift24 = prod64_q[63:24];

    wire signed [7:0]  q_lin   = (shift24 <= -40'sd128) ? -8'sd128 : (shift24 >= 40'sd127) ? 8'sd127 : shift24[7:0];
    wire        [7:0]  q_act   = cfg_silu ? silu_lut[q_lin] : q_lin;

    wire [12:0] dst_addr = (((oy * out_w) + ox) * cout_groups) + oc[7:2];

    // TX FSM (triggered by custom instruction funct3=3)
    logic        tx_active;
    logic        tx_done;
    logic [15:0] tx_cnt;

    assign m_axis_tvalid = tx_active;
    assign m_axis_tdata  = out_mem[tx_cnt[12:0]];
    assign m_axis_tkeep  = 4'hF;
    assign m_axis_tlast  = tx_active && (tx_cnt + 16'd1 >= out_words);

    always_comb begin
        cmd_ready = 1'b1;
        cmd_rd    = 32'd0;
        if (cmd_valid) begin
            case (cmd_funct3)
                3'd0: begin
                    cmd_ready = (rx_state == RX_DONE);
                    cmd_rd    = {24'd0, cfg_cout};
                end
                3'd1: cmd_ready = 1'b1;
                3'd2: cmd_ready = (cstate == C_DONE);
                3'd3: begin
                    cmd_ready = tx_done;
                    cmd_rd    = {16'd0, out_words};
                end
                default: cmd_ready = 1'b1;
            endcase
        end
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            cstate    <= C_IDLE;
            oy <= 8'd0; ox <= 8'd0; oc <= 8'd0; ky <= 2'd0; kx <= 2'd0; icg <= 6'd0;
            acc <= 32'sd0; pack4_reg <= 32'd0;
            mult_s_q <= 32'sd0; prod64_mid_q <= 64'sd0; prod64_q <= 64'sd0; dst_row_q <= 16'd0; q_act_q <= 8'd0; dst_addr_q <= 13'd0;
            in_pix_q <= 16'd0; pad_zero_1 <= 1'b0; pad_zero_2 <= 1'b0; oc_cin_q <= 14'd0; tap_idx_q <= 4'd0; in_rd_addr_pipe <= 13'd0; w_rd_addr_pipe <= 16'd0; in_rd_addr_q <= 13'd0; w_rd_addr_q <= 16'd0; pad_zero_q <= 1'b0;
            m0_q <= 16'sd0; m1_q <= 16'sd0; m2_q <= 16'sd0; m3_q <= 16'sd0;
            tx_active <= 1'b0; tx_done <= 1'b0; tx_cnt <= 16'd0;
        end else begin
            tx_done <= 1'b0;

            case (cstate)
                C_IDLE: begin
                    if (cmd_valid && cmd_funct3 == 3'd2) begin
                        oy <= 8'd0; ox <= 8'd0; oc <= 8'd0;
                        cstate <= C_INIT;
                    end
                end
                C_INIT: begin
                    ky <= 2'd0; kx <= 2'd0; icg <= 6'd0;
                    acc <= bias_mem[oc];
                    cstate <= C_ADDR1;
                end
                C_ADDR1: begin
                    in_pix_q   <= (iy_s[7:0] * cfg_win) + {8'd0, ix_s[7:0]};
                    pad_zero_1 <= pad_zero;
                    oc_cin_q   <= (oc * cin_groups) + {8'd0, icg};
                    tap_idx_q  <= tap_idx;
                    cstate     <= C_ADDR2;
                end
                C_ADDR2: begin
                    in_rd_addr_pipe <= (in_pix_q * cin_groups) + {10'd0, icg};
                    w_rd_addr_pipe  <= (oc_cin_q * k_taps) + {12'd0, tap_idx_q};
                    pad_zero_2      <= pad_zero_1;
                    cstate          <= C_ADDR3;
                end
                C_ADDR3: begin
                    in_rd_addr_q <= in_rd_addr_pipe;
                    w_rd_addr_q  <= w_rd_addr_pipe;
                    pad_zero_q   <= pad_zero_2;
                    cstate       <= C_RD_REQ;
                end
                C_RD_REQ: cstate <= C_MUL;
                C_MUL: begin
                    m0_q   <= m0;
                    m1_q   <= m1;
                    m2_q   <= m2;
                    m3_q   <= m3;
                    cstate <= C_MAC;
                end
                C_MAC: begin
                    acc <= acc + {{14{dot4_q[17]}}, dot4_q};
                    if (icg + 6'd1 < cin_groups) begin
                        icg <= icg + 6'd1;
                        cstate <= C_ADDR1;
                    end else begin
                        icg <= 6'd0;
                        if (cfg_k3 && kx < 2'd2) begin
                            kx <= kx + 2'd1;
                            cstate <= C_ADDR1;
                        end else begin
                            kx <= 2'd0;
                            if (cfg_k3 && ky < 2'd2) begin
                                ky <= ky + 2'd1;
                                cstate <= C_ADDR1;
                            end else begin
                                cstate <= C_QUANT;
                            end
                        end
                    end
                end
                C_QUANT: begin
                    mult_s_q  <= $signed({1'b0, req_mem[oc][30:0]});
                    dst_row_q <= (oy * out_w) + {8'd0, ox};
                    cstate    <= C_QUANT2;
                end
                C_QUANT2: begin
                    prod64_mid_q <= acc * mult_s_q;
                    dst_addr_q   <= (dst_row_q * cout_groups) + {7'd0, oc[7:2]};
                    cstate       <= C_QUANT2B;
                end
                C_QUANT2B: begin
                    prod64_q <= prod64_mid_q;
                    cstate   <= C_QUANT3;
                end
                C_QUANT3: begin
                    q_act_q <= q_act;
                    cstate  <= C_QUANT4;
                end
                C_QUANT4: begin
                    pack4_reg[oc[1:0]*8 +: 8] <= q_act_q;
                    if (oc[1:0] == 2'd3 || (oc + 8'd1 == cfg_cout)) begin
                        automatic logic [31:0] wr_w = pack4_reg;
                        wr_w[oc[1:0]*8 +: 8] = q_act_q;
                        out_mem[dst_addr_q] <= wr_w;
                    end
                    if (oc + 8'd1 < cfg_cout) begin
                        oc <= oc + 8'd1;
                        cstate <= C_INIT;
                    end else begin
                        oc <= 8'd0;
                        if (ox + 8'd1 < out_w) begin
                            ox <= ox + 8'd1;
                            cstate <= C_INIT;
                        end else begin
                            ox <= 8'd0;
                            if (oy + 8'd1 < out_h) begin
                                oy <= oy + 8'd1;
                                cstate <= C_INIT;
                            end else begin
                                cstate <= C_DONE;
                            end
                        end
                    end
                end
                C_DONE: cstate <= C_IDLE;
                default: cstate <= C_IDLE;
            endcase

            if (!tx_active && cmd_valid && cmd_funct3 == 3'd3 && !tx_done) begin
                tx_active <= 1'b1;
                tx_cnt    <= 16'd0;
            end else if (tx_active && m_axis_tvalid && m_axis_tready) begin
                if (tx_cnt + 16'd1 >= out_words) begin
                    tx_active <= 1'b0;
                    tx_done   <= 1'b1;
                    tx_cnt    <= 16'd0;
                end else begin
                    tx_cnt <= tx_cnt + 16'd1;
                end
            end
        end
    end

endmodule