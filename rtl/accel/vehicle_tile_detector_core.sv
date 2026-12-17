`timescale 1ns / 1ps

// Single-MAC signed INT8 detector for 160x160 native-resolution grayscale tiles.
// Architecture: 1 -> 10 -> 16 -> 24 -> 24 -> 24 -> 18 (19,242 weights, 63x63 RF).
// Fully pipelined address, BRAM mux, MAC, and requantization stages for 100 MHz timing closure.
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
    localparam integer FRAME_N  = TILE_SIZE * TILE_SIZE;                    // 25,600
    localparam integer FMAP_A_N = (TILE_SIZE / 2) * (TILE_SIZE / 2) * 10;   // 64,000
    localparam integer FMAP_B_N = (TILE_SIZE / 4) * (TILE_SIZE / 4) * 16;   // 25,600
    localparam integer GRID     = TILE_SIZE / 8;                            // 20

    localparam logic [3:0] IDLE          = 4'd0,
                           OUT_INIT      = 4'd1,
                           MAC_COORD     = 4'd2,
                           MAC_ADDR      = 4'd3,
                           MAC_REQ       = 4'd4,
                           MAC_SEL       = 4'd5,
                           MAC_MUL       = 4'd6,
                           MAC_ACC       = 4'd7,
                           REQUANT_MUL1  = 4'd8,
                           REQUANT_MUL2  = 4'd9,
                           REQUANT_SHIFT = 4'd10,
                           WRITE_OUT     = 4'd11,
                           NEXT_LAYER    = 4'd12;

    logic [3:0] state;
    logic [2:0] layer, layer_q;
    logic compute_bank, compute_bank_q;
    logic [6:0] oy, ox;
    logic [5:0] oc, ic;
    logic [1:0] ky, kx;
    logic signed [31:0] accum;
    logic signed [7:0]  act_sel_q, weight_sel_q;
    logic signed [15:0] mac_product_q;
    logic signed [31:0] requant_val_q;
    logic signed [63:0] req_prod_s1, req_prod_q;
    logic signed [7:0]  result_q;

    // Two-stage coordinate -> BRAM address pipeline
    logic [9:0]  iy_u_r, ix_u_r;
    logic [15:0] safe_in_index_r;
    logic [14:0] global_w_index_r;
    logic [15:0] out_index_r;
    logic        oob_addr_r, oob_req_r;

    // Power-of-2 partitioned Block RAMs (25,600 = 16,384 + 8,192 + 1,024)
    (* ram_style = "block" *) logic [7:0] frame_mem0_b0 [0:16383];
    (* ram_style = "block" *) logic [7:0] frame_mem0_b1 [0:8191];
    (* ram_style = "block" *) logic [7:0] frame_mem0_b2 [0:1023];

    (* ram_style = "block" *) logic [7:0] frame_mem1_b0 [0:16383];
    (* ram_style = "block" *) logic [7:0] frame_mem1_b1 [0:8191];
    (* ram_style = "block" *) logic [7:0] frame_mem1_b2 [0:1023];

    (* ram_style = "block" *) logic signed [7:0] fmap_a [0:65535];

    (* ram_style = "block" *) logic signed [7:0] fmap_b_b0 [0:16383];
    (* ram_style = "block" *) logic signed [7:0] fmap_b_b1 [0:8191];
    (* ram_style = "block" *) logic signed [7:0] fmap_b_b2 [0:1023];

    // Weight ROM partitioned into 16,384 + 4,096 (5 RAMB36E1 total)
    (* ram_style = "block" *) logic signed [7:0] weight_rom_lo [0:16383];
    (* ram_style = "block" *) logic signed [7:0] weight_rom_hi [0:4095];

    logic [7:0] fmem0_b0_q, fmem0_b1_q, fmem0_b2_q;
    logic [7:0] fmem1_b0_q, fmem1_b1_q, fmem1_b2_q;
    logic signed [7:0] fmapa_q;
    logic signed [7:0] fmapb_b0_q, fmapb_b1_q, fmapb_b2_q;
    logic signed [7:0] w_lo_q, w_hi_q;

    logic [1:0] in_bank_sel_q;
    logic       w_hi_sel_q;
    logic       oob_q;

    logic [7:0]        fmem0_q, fmem1_q;
    logic signed [7:0] fmapb_q, weight_q;

    assign fmem0_q  = !in_bank_sel_q[1] ? fmem0_b0_q : (!in_bank_sel_q[0] ? fmem0_b1_q : fmem0_b2_q);
    assign fmem1_q  = !in_bank_sel_q[1] ? fmem1_b0_q : (!in_bank_sel_q[0] ? fmem1_b1_q : fmem1_b2_q);
    assign fmapb_q  = !in_bank_sel_q[1] ? fmapb_b0_q : (!in_bank_sel_q[0] ? fmapb_b1_q : fmapb_b2_q);
    assign weight_q = w_hi_sel_q ? w_hi_q : w_lo_q;

    logic signed [31:0] b0 [0:9],  b1 [0:15], b2 [0:23], b3 [0:23], b4 [0:23], b5 [0:17];
    logic signed [31:0] r0 [0:9],  r1 [0:15], r2 [0:23], r3 [0:23], r4 [0:23], r5 [0:17];

    initial begin : load_weights
        logic signed [7:0] w_init [0:19241];
        integer idx;
        $readmemh({WEIGHT_DIR, "/all_weights.hex"}, w_init);
        for (idx = 0; idx < 16384; idx = idx + 1)
            weight_rom_lo[idx] = w_init[idx];
        for (idx = 0; idx < 4096; idx = idx + 1) begin
            if ((16384 + idx) < 19242) weight_rom_hi[idx] = w_init[16384 + idx];
            else                       weight_rom_hi[idx] = 8'sd0;
        end
        $readmemh({WEIGHT_DIR, "/conv1_bias.hex"}, b0); $readmemh({WEIGHT_DIR, "/conv1_requant.hex"}, r0);
        $readmemh({WEIGHT_DIR, "/conv2_bias.hex"}, b1); $readmemh({WEIGHT_DIR, "/conv2_requant.hex"}, r1);
        $readmemh({WEIGHT_DIR, "/conv3_bias.hex"}, b2); $readmemh({WEIGHT_DIR, "/conv3_requant.hex"}, r2);
        $readmemh({WEIGHT_DIR, "/conv4_bias.hex"}, b3); $readmemh({WEIGHT_DIR, "/conv4_requant.hex"}, r3);
        $readmemh({WEIGHT_DIR, "/conv5_bias.hex"}, b4); $readmemh({WEIGHT_DIR, "/conv5_requant.hex"}, r4);
        $readmemh({WEIGHT_DIR, "/head_bias.hex"},  b5); $readmemh({WEIGHT_DIR, "/head_requant.hex"},  r5);
    end

    logic [7:0] in_w, in_h, out_w, out_h;
    logic [5:0] in_c, out_c;
    logic [14:0] w_base;
    logic stride2;

    logic signed [9:0] iy, ix;
    logic oob;
    logic [9:0]  iy_u, ix_u;
    logic [15:0] in_w_mul_iy, pix_idx, safe_in_index;
    logic [11:0] oc_mul_inc;
    logic [14:0] weight_index, global_w_index;
    logic [11:0] out_w_mul_oy, out_pix;
    logic [15:0] out_index;

    logic signed [7:0] act_q;
    logic signed [31:0] bias_value, requant_value;

    always_comb begin
        case (layer)
            3'd0: begin in_w=8'd160; in_h=8'd160; in_c=6'd1;  out_w=8'd80; out_h=8'd80; out_c=6'd10; stride2=1'b1; w_base=15'd0;     end
            3'd1: begin in_w=8'd80;  in_h=8'd80;  in_c=6'd10; out_w=8'd40; out_h=8'd40; out_c=6'd16; stride2=1'b1; w_base=15'd90;    end
            3'd2: begin in_w=8'd40;  in_h=8'd40;  in_c=6'd16; out_w=8'd20; out_h=8'd20; out_c=6'd24; stride2=1'b1; w_base=15'd1530;  end
            3'd3: begin in_w=8'd20;  in_h=8'd20;  in_c=6'd24; out_w=8'd20; out_h=8'd20; out_c=6'd24; stride2=1'b0; w_base=15'd4986;  end
            3'd4: begin in_w=8'd20;  in_h=8'd20;  in_c=6'd24; out_w=8'd20; out_h=8'd20; out_c=6'd24; stride2=1'b0; w_base=15'd10170; end
            default: begin in_w=8'd20; in_h=8'd20; in_c=6'd24; out_w=8'd20; out_h=8'd20; out_c=6'd18; stride2=1'b0; w_base=15'd15354; end
        endcase

        // Stage 1 (MAC_COORD): coordinate bounds & weight index
        iy = (stride2 ? $signed({2'b00, oy, 1'b0}) : $signed({3'b000, oy})) + $signed({8'd0, ky}) - 10'sd1;
        ix = (stride2 ? $signed({2'b00, ox, 1'b0}) : $signed({3'b000, ox})) + $signed({8'd0, kx}) - 10'sd1;
        oob = (iy < 10'sd0) || (iy >= $signed({2'b00, in_h})) || (ix < 10'sd0) || (ix >= $signed({2'b00, in_w}));

        iy_u = oob ? 10'd0 : iy[9:0];
        ix_u = oob ? 10'd0 : ix[9:0];

        case (layer)
            3'd0:    oc_mul_inc = {6'd0, oc};                                         // * 1 + 0
            3'd1:    oc_mul_inc = ({6'd0, oc} << 3) + ({6'd0, oc} << 1) + {6'd0, ic}; // * 10 + ic
            3'd2:    oc_mul_inc = ({6'd0, oc} << 4) + {6'd0, ic};                     // * 16 + ic
            default: oc_mul_inc = ({6'd0, oc} << 4) + ({6'd0, oc} << 3) + {6'd0, ic}; // * 24 + ic
        endcase
        weight_index   = ({3'd0, oc_mul_inc} << 3) + {3'd0, oc_mul_inc} + ({13'd0, ky} << 1) + {13'd0, ky} + {13'd0, kx};
        global_w_index = w_base + weight_index;

        // Stage 2 (MAC_ADDR): linear feature index from registered iy_u_r / ix_u_r
        case (layer)
            3'd0:    in_w_mul_iy = ({6'd0, iy_u_r} << 7) + ({6'd0, iy_u_r} << 5); // * 160
            3'd1:    in_w_mul_iy = ({6'd0, iy_u_r} << 6) + ({6'd0, iy_u_r} << 4); // * 80
            3'd2:    in_w_mul_iy = ({6'd0, iy_u_r} << 5) + ({6'd0, iy_u_r} << 3); // * 40
            default: in_w_mul_iy = ({6'd0, iy_u_r} << 4) + ({6'd0, iy_u_r} << 2); // * 20
        endcase
        pix_idx = in_w_mul_iy + {6'd0, ix_u_r};

        case (layer)
            3'd0:    safe_in_index = pix_idx;                                         // * 1 + 0
            3'd1:    safe_in_index = (pix_idx << 3) + (pix_idx << 1) + {10'd0, ic};   // * 10 + ic
            3'd2:    safe_in_index = (pix_idx << 4) + {10'd0, ic};                    // * 16 + ic
            default: safe_in_index = (pix_idx << 4) + (pix_idx << 3) + {10'd0, ic};   // * 24 + ic
        endcase

        // Output write index (computed in REQUANT_MUL1)
        case (layer)
            3'd0:    out_w_mul_oy = ({5'd0, oy} << 6) + ({5'd0, oy} << 4); // * 80
            3'd1:    out_w_mul_oy = ({5'd0, oy} << 5) + ({5'd0, oy} << 3); // * 40
            default: out_w_mul_oy = ({5'd0, oy} << 4) + ({5'd0, oy} << 2); // * 20
        endcase
        out_pix = out_w_mul_oy + {5'd0, ox};

        case (layer)
            3'd0:    out_index = ({4'd0, out_pix} << 3) + ({4'd0, out_pix} << 1) + {10'd0, oc}; // * 10 + oc
            3'd1:    out_index = ({4'd0, out_pix} << 4) + {10'd0, oc};                          // * 16 + oc
            3'd5:    out_index = ({4'd0, out_pix} << 4) + ({4'd0, out_pix} << 1) + {10'd0, oc}; // * 18 + oc
            default: out_index = ({4'd0, out_pix} << 4) + ({4'd0, out_pix} << 3) + {10'd0, oc}; // * 24 + oc
        endcase

        bias_value = 0;
        requant_value = 0;
        case (layer)
            3'd0: begin bias_value = b0[oc]; requant_value = r0[oc]; end
            3'd1: begin bias_value = b1[oc]; requant_value = r1[oc]; end
            3'd2: begin bias_value = b2[oc]; requant_value = r2[oc]; end
            3'd3: begin bias_value = b3[oc]; requant_value = r3[oc]; end
            3'd4: begin bias_value = b4[oc]; requant_value = r4[oc]; end
            default: begin bias_value = b5[oc]; requant_value = r5[oc]; end
        endcase

        if (oob_q) act_q = 8'sd0;
        else case (layer_q)
            3'd0: act_q = compute_bank_q ? {1'b0, fmem1_q[7:1]} : {1'b0, fmem0_q[7:1]};
            3'd1: act_q = fmapa_q;
            3'd2: act_q = fmapb_q;
            3'd3: act_q = fmapa_q;
            3'd4: act_q = fmapb_q;
            default: act_q = fmapa_q;
        endcase
    end

    function automatic logic signed [7:0] requantize_shift(
        input logic signed [63:0] product,
        input logic apply_relu
    );
        logic signed [63:0] rounded;
        begin
            if (product >= 0) rounded = (product + 64'sd8388608) >>> 24;
            else              rounded = -(((-product) + 64'sd8388608) >>> 24);
            if (apply_relu && rounded < 0) requantize_shift = 8'sd0;
            else if (rounded > 127)        requantize_shift = 8'sd127;
            else if (rounded < -127)       requantize_shift = -8'sd127;
            else                           requantize_shift = rounded[7:0];
        end
    endfunction

    // Unconditional synchronous reads/writes driven strictly from registered addresses
    always_ff @(posedge clk) begin
        if (frame_we && frame_addr < FRAME_N) begin
            if (frame_write_bank) begin
                if (!frame_addr[14])      frame_mem1_b0[frame_addr[13:0]] <= frame_data;
                else if (!frame_addr[13]) frame_mem1_b1[frame_addr[12:0]] <= frame_data;
                else                      frame_mem1_b2[frame_addr[9:0]]  <= frame_data;
            end else begin
                if (!frame_addr[14])      frame_mem0_b0[frame_addr[13:0]] <= frame_data;
                else if (!frame_addr[13]) frame_mem0_b1[frame_addr[12:0]] <= frame_data;
                else                      frame_mem0_b2[frame_addr[9:0]]  <= frame_data;
            end
        end

        if (state == WRITE_OUT) begin
            if (layer == 3'd0 || layer == 3'd2 || layer == 3'd4) begin
                fmap_a[out_index_r] <= result_q;
            end else if (layer == 3'd1 || layer == 3'd3) begin
                if (!out_index_r[14])      fmap_b_b0[out_index_r[13:0]] <= result_q;
                else if (!out_index_r[13]) fmap_b_b1[out_index_r[12:0]] <= result_q;
                else                       fmap_b_b2[out_index_r[9:0]]  <= result_q;
            end
        end

        fmem0_b0_q <= frame_mem0_b0[safe_in_index_r[13:0]];
        fmem0_b1_q <= frame_mem0_b1[safe_in_index_r[12:0]];
        fmem0_b2_q <= frame_mem0_b2[safe_in_index_r[9:0]];

        fmem1_b0_q <= frame_mem1_b0[safe_in_index_r[13:0]];
        fmem1_b1_q <= frame_mem1_b1[safe_in_index_r[12:0]];
        fmem1_b2_q <= frame_mem1_b2[safe_in_index_r[9:0]];

        fmapa_q    <= fmap_a[safe_in_index_r];

        fmapb_b0_q <= fmap_b_b0[safe_in_index_r[13:0]];
        fmapb_b1_q <= fmap_b_b1[safe_in_index_r[12:0]];
        fmapb_b2_q <= fmap_b_b2[safe_in_index_r[9:0]];

        w_lo_q     <= weight_rom_lo[global_w_index_r[13:0]];
        w_hi_q     <= weight_rom_hi[global_w_index_r[11:0]];

        in_bank_sel_q  <= safe_in_index_r[14:13];
        w_hi_sel_q     <= global_w_index_r[14];
        oob_q          <= oob_req_r;
        layer_q        <= layer;
        compute_bank_q <= compute_bank;
    end

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            logit_we <= 1'b0; logit_addr <= 14'd0; logit_data <= 8'sd0;
        end else begin
            logit_we <= 1'b0;
            if (state == WRITE_OUT && layer == 3'd5) begin
                logit_we   <= 1'b1;
                logit_addr <= out_index_r[13:0];
                logit_data <= result_q;
            end
        end
    end

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn) begin
            state <= IDLE; layer <= 3'd0; compute_bank <= 1'b0;
            oy <= 7'd0; ox <= 7'd0; oc <= 6'd0; ic <= 6'd0; ky <= 2'd0; kx <= 2'd0;
            accum <= 32'sd0; act_sel_q <= 8'sd0; weight_sel_q <= 8'sd0;
            mac_product_q <= 16'sd0; requant_val_q <= 32'sd0;
            req_prod_s1 <= 64'sd0; req_prod_q <= 64'sd0;
            iy_u_r <= 10'd0; ix_u_r <= 10'd0;
            safe_in_index_r <= 16'd0; global_w_index_r <= 15'd0; out_index_r <= 16'd0;
            oob_addr_r <= 1'b0; oob_req_r <= 1'b0;
            result_q <= 8'sd0; busy <= 1'b0; done <= 1'b0;
        end else begin
            done <= 1'b0;
            case (state)
                IDLE: if (start) begin
                    compute_bank <= start_bank; layer <= 3'd0;
                    oy <= 7'd0; ox <= 7'd0; oc <= 6'd0; busy <= 1'b1; state <= OUT_INIT;
                end
                OUT_INIT: begin
                    accum <= bias_value; ic <= 6'd0; ky <= 2'd0; kx <= 2'd0; state <= MAC_COORD;
                end
                MAC_COORD: begin
                    iy_u_r           <= iy_u;
                    ix_u_r           <= ix_u;
                    oob_addr_r       <= oob;
                    global_w_index_r <= global_w_index;
                    state            <= MAC_ADDR;
                end
                MAC_ADDR: begin
                    safe_in_index_r <= safe_in_index;
                    oob_req_r       <= oob_addr_r;
                    state           <= MAC_REQ;
                end
                MAC_REQ: begin
                    state <= MAC_SEL;
                end
                MAC_SEL: begin
                    act_sel_q    <= act_q;
                    weight_sel_q <= weight_q;
                    state        <= MAC_MUL;
                end
                MAC_MUL: begin
                    mac_product_q <= $signed(act_sel_q) * $signed(weight_sel_q);
                    state         <= MAC_ACC;
                end
                MAC_ACC: begin
                    accum <= accum + {{16{mac_product_q[15]}}, mac_product_q};
                    if (ic == in_c - 1'b1 && kx == 2'd2 && ky == 2'd2) begin
                        requant_val_q <= requant_value;
                        state         <= REQUANT_MUL1;
                    end else if (ic != in_c - 1'b1) begin
                        ic <= ic + 1'b1; state <= MAC_COORD;
                    end else begin
                        ic <= 6'd0;
                        if (kx != 2'd2) kx <= kx + 1'b1;
                        else begin kx <= 2'd0; ky <= ky + 1'b1; end
                        state <= MAC_COORD;
                    end
                end
                REQUANT_MUL1: begin
                    req_prod_s1 <= $signed({{32{accum[31]}}, accum}) * $signed({{32{requant_val_q[31]}}, requant_val_q});
                    out_index_r <= out_index;
                    state       <= REQUANT_MUL2;
                end
                REQUANT_MUL2: begin
                    req_prod_q <= req_prod_s1;
                    state      <= REQUANT_SHIFT;
                end
                REQUANT_SHIFT: begin
                    result_q <= requantize_shift(req_prod_q, layer < 3'd5);
                    state <= WRITE_OUT;
                end
                WRITE_OUT: begin
                    if (oc != out_c - 1'b1) begin
                        oc <= oc + 1'b1;
                    end else begin
                        oc <= 6'd0;
                        if (ox != out_w - 1'b1) ox <= ox + 1'b1;
                        else begin
                            ox <= 7'd0;
                            if (oy != out_h - 1'b1) oy <= oy + 1'b1;
                            else state <= NEXT_LAYER;
                        end
                    end
                    if (!(oy == out_h - 1'b1 && ox == out_w - 1'b1 && oc == out_c - 1'b1)) state <= OUT_INIT;
                end
                NEXT_LAYER: begin
                    if (layer == 3'd5) begin busy <= 1'b0; done <= 1'b1; state <= IDLE; end
                    else begin layer <= layer + 1'b1; oy <= 7'd0; ox <= 7'd0; oc <= 6'd0; state <= OUT_INIT; end
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule