`timescale 1ns / 1ps

module adas_feature_reducer (
    input  logic         clk,
    input  logic         resetn,

    input  logic         start,

    input  logic [127:0] feature_bus,
    input  logic         feature_valid,
    input  logic         feature_fire,
    input  logic         last_vector,

    output logic         busy,
    output logic         done,

    output logic [7:0]   global_max,
    output logic [31:0]  activation_sum,
    output logic [31:0]  active_count
);

    // ============================================================
    // Stage 1 registers
    // 16 lanes -> 8 results
    // ============================================================

    logic [7:0] stage1_max [0:7];
    logic [8:0] stage1_sum [0:7];
    logic [1:0] stage1_cnt [0:7];

    logic stage1_valid;
    logic stage1_last;


    // ============================================================
    // Stage 2 registers
    // 8 results -> 4 results
    // ============================================================

    logic [7:0] stage2_max [0:3];
    logic [9:0] stage2_sum [0:3];
    logic [2:0] stage2_cnt [0:3];

    logic stage2_valid;
    logic stage2_last;


    // ============================================================
    // Stage 3 registers
    // 4 results -> 2 results
    // ============================================================

    logic [7:0]  stage3_max [0:1];
    logic [10:0] stage3_sum [0:1];
    logic [3:0]  stage3_cnt [0:1];

    logic stage3_valid;
    logic stage3_last;


    // ============================================================
    // Stage 4 registers
    // 2 results -> 1 result
    // ============================================================

    logic [7:0]  stage4_max;
    logic [11:0] stage4_sum;
    logic [4:0]  stage4_cnt;

    logic stage4_valid;
    logic stage4_last;


    // ============================================================
    // Input transaction
    // ============================================================

    logic input_fire;

    assign input_fire =
        busy &&
        feature_valid &&
        feature_fire;


    // ============================================================
    // TRUE REGISTERED PIPELINE
    //
    // IMPORTANT:
    // Every pipeline register uses NONBLOCKING <=.
    //
    // This ensures:
    //
    // Stage 2 sees PREVIOUS Stage 1 values
    // Stage 3 sees PREVIOUS Stage 2 values
    // Stage 4 sees PREVIOUS Stage 3 values
    //
    // Therefore each stage occupies a separate clock period.
    // ============================================================

    always_ff @(posedge clk) begin

        if (!resetn) begin

            // ----------------------------------------------------
            // Stage 1
            // ----------------------------------------------------

            stage1_valid <= 1'b0;
            stage1_last  <= 1'b0;

            for (int i = 0; i < 8; i++) begin
                stage1_max[i] <= 8'd0;
                stage1_sum[i] <= 9'd0;
                stage1_cnt[i] <= 2'd0;
            end


            // ----------------------------------------------------
            // Stage 2
            // ----------------------------------------------------

            stage2_valid <= 1'b0;
            stage2_last  <= 1'b0;

            for (int i = 0; i < 4; i++) begin
                stage2_max[i] <= 8'd0;
                stage2_sum[i] <= 10'd0;
                stage2_cnt[i] <= 3'd0;
            end


            // ----------------------------------------------------
            // Stage 3
            // ----------------------------------------------------

            stage3_valid <= 1'b0;
            stage3_last  <= 1'b0;

            for (int i = 0; i < 2; i++) begin
                stage3_max[i] <= 8'd0;
                stage3_sum[i] <= 11'd0;
                stage3_cnt[i] <= 4'd0;
            end


            // ----------------------------------------------------
            // Stage 4
            // ----------------------------------------------------

            stage4_valid <= 1'b0;
            stage4_last  <= 1'b0;

            stage4_max <= 8'd0;
            stage4_sum <= 12'd0;
            stage4_cnt <= 5'd0;

        end
        else begin

            // ====================================================
            // STAGE 1
            // ====================================================

            stage1_valid <= input_fire;
            stage1_last  <= input_fire && last_vector;

            if (input_fire) begin

                for (int i = 0; i < 8; i++) begin

                    stage1_max[i] <=
                        (feature_bus[i*16 +: 8] >
                         feature_bus[i*16+8 +: 8])
                        ? feature_bus[i*16 +: 8]
                        : feature_bus[i*16+8 +: 8];

                    stage1_sum[i] <=
                        feature_bus[i*16 +: 8] +
                        feature_bus[i*16+8 +: 8];

                    stage1_cnt[i] <=
                        (feature_bus[i*16 +: 8] != 8'd0) +
                        (feature_bus[i*16+8 +: 8] != 8'd0);

                end

            end


            // ====================================================
            // STAGE 2
            // ====================================================

            stage2_valid <= stage1_valid;
            stage2_last  <= stage1_last;

            if (stage1_valid) begin

                for (int i = 0; i < 4; i++) begin

                    stage2_max[i] <=
                        (stage1_max[i*2] >
                         stage1_max[i*2+1])
                        ? stage1_max[i*2]
                        : stage1_max[i*2+1];

                    stage2_sum[i] <=
                        stage1_sum[i*2] +
                        stage1_sum[i*2+1];

                    stage2_cnt[i] <=
                        stage1_cnt[i*2] +
                        stage1_cnt[i*2+1];

                end

            end


            // ====================================================
            // STAGE 3
            // ====================================================

            stage3_valid <= stage2_valid;
            stage3_last  <= stage2_last;

            if (stage2_valid) begin

                for (int i = 0; i < 2; i++) begin

                    stage3_max[i] <=
                        (stage2_max[i*2] >
                         stage2_max[i*2+1])
                        ? stage2_max[i*2]
                        : stage2_max[i*2+1];

                    stage3_sum[i] <=
                        stage2_sum[i*2] +
                        stage2_sum[i*2+1];

                    stage3_cnt[i] <=
                        stage2_cnt[i*2] +
                        stage2_cnt[i*2+1];

                end

            end


            // ====================================================
            // STAGE 4
            // ====================================================

            stage4_valid <= stage3_valid;
            stage4_last  <= stage3_last;

            if (stage3_valid) begin

                stage4_max <=
                    (stage3_max[0] >
                     stage3_max[1])
                    ? stage3_max[0]
                    : stage3_max[1];

                stage4_sum <=
                    {1'b0, stage3_sum[0]} +
                    {1'b0, stage3_sum[1]};

                stage4_cnt <=
                    {1'b0, stage3_cnt[0]} +
                    {1'b0, stage3_cnt[1]};

            end

        end

    end


    // ============================================================
    // FINAL ACCUMULATOR
    //
    // stage4_* is a registered result, so this accumulator now
    // receives the result one full clock after stage 4 logic.
    // ============================================================

    always_ff @(posedge clk) begin

        if (!resetn) begin

            busy           <= 1'b0;
            done           <= 1'b0;

            global_max     <= 8'd0;
            activation_sum <= 32'd0;
            active_count   <= 32'd0;

        end
        else begin

            // ----------------------------------------------------
            // Start new reduction
            // ----------------------------------------------------

            if (start && !busy) begin

                busy           <= 1'b1;
                done           <= 1'b0;

                global_max     <= 8'd0;
                activation_sum <= 32'd0;
                active_count   <= 32'd0;

            end


            // ----------------------------------------------------
            // Accumulate completed stage-4 vector
            // ----------------------------------------------------

            if (stage4_valid) begin

                if (stage4_max > global_max)
                    global_max <= stage4_max;

                activation_sum <=
                    activation_sum +
                    {{20{1'b0}}, stage4_sum};

                active_count <=
                    active_count +
                    {{27{1'b0}}, stage4_cnt};


                // ------------------------------------------------
                // Last vector
                // ------------------------------------------------

                if (stage4_last) begin

                    busy <= 1'b0;
                    done <= 1'b1;

                end

            end

        end

    end

endmodule
