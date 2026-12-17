`timescale 1ns / 1ps

module adas_feature_reducer_tb;

    logic clk;
    logic resetn;

    logic        start;
    logic [127:0] feature_bus;
    logic        feature_valid;
    logic        feature_fire;
    logic        last_vector;

    wire        busy;
    wire        done;
    wire [7:0]  global_max;
    wire [31:0] activation_sum;
    wire [31:0] active_count;

    integer errors;

    // ------------------------------------------------------------
    // DUT
    // ------------------------------------------------------------

    adas_feature_reducer dut (
        .clk                 (clk),
        .resetn              (resetn),

        .start               (start),

        .feature_bus         (feature_bus),
        .feature_valid       (feature_valid),
        .feature_fire        (feature_fire),
        .last_vector         (last_vector),

        .busy                (busy),
        .done                (done),

        .global_max          (global_max),
        .activation_sum      (activation_sum),
        .active_count        (active_count)
    );

    // ------------------------------------------------------------
    // Clock
    // ------------------------------------------------------------

    always #5 clk = ~clk;

    // ------------------------------------------------------------
    // Test one complete 225-vector inference
    // ------------------------------------------------------------

    task automatic run_case_pattern;
        integer v;
        integer lane;
        integer value;
        integer expected_max;
        integer expected_sum;
        integer expected_active;

        reg [127:0] vec;

        begin

            expected_max    = 0;
            expected_sum    = 0;
            expected_active = 0;

            // --------------------------------------------
            // Start inference
            // --------------------------------------------

            start = 1'b1;
            feature_valid = 1'b0;
            feature_fire  = 1'b0;
            last_vector   = 1'b0;
            feature_bus   = 128'd0;

            @(posedge clk);
            #1;

            start = 1'b0;

            if (!busy) begin
                $display("[FAIL] Reducer did not enter BUSY state.");
                errors = errors + 1;
            end

            // --------------------------------------------
            // Send all 225 vectors
            // --------------------------------------------

            for (v = 0; v < 225; v = v + 1) begin

                vec = 128'd0;

                for (lane = 0; lane < 16; lane = lane + 1) begin

                    value = (v * 16 + lane) % 256;

                    vec[lane*8 +: 8] = value[7:0];

                    if (value > expected_max)
                        expected_max = value;

                    expected_sum = expected_sum + value;

                    if (value != 0)
                        expected_active = expected_active + 1;

                end

                feature_bus   = vec;
                feature_valid = 1'b1;
                feature_fire  = 1'b1;
                last_vector   = (v == 224);

                @(posedge clk);
                #1;

                if (v != 224) begin
                    if (done) begin
                        $display("[FAIL] done asserted early at vector %0d.", v + 1);
                        errors = errors + 1;
                    end
                end

            end

            feature_valid = 1'b0;
            feature_fire  = 1'b0;
            last_vector   = 1'b0;
            feature_bus   = 128'd0;

            repeat (4) begin
                @(posedge clk);
                #1;
            end

            if (!done) begin
                $display("[FAIL] done was not asserted after the pipeline drained.");
                errors = errors + 1;
            end

            if (busy) begin
                $display("[FAIL] busy remained asserted after the pipeline drained.");
                errors = errors + 1;
            end

            // --------------------------------------------
            // Compare final results
            // --------------------------------------------

            $display("");
            $display("==============================================");
            $display("ADAS REDUCER PATTERN TEST");
            $display("==============================================");

            $display("[EXP] global_max     = %0d", expected_max);
            $display("[RTL] global_max     = %0d", global_max);

            $display("[EXP] activation_sum = %0d", expected_sum);
            $display("[RTL] activation_sum = %0d", activation_sum);

            $display("[EXP] active_count   = %0d", expected_active);
            $display("[RTL] active_count   = %0d", active_count);

            if (global_max !== expected_max[7:0]) begin
                $display("[FAIL] global_max mismatch.");
                errors = errors + 1;
            end

            if (activation_sum !== expected_sum[31:0]) begin
                $display("[FAIL] activation_sum mismatch.");
                errors = errors + 1;
            end

            if (active_count !== expected_active[31:0]) begin
                $display("[FAIL] active_count mismatch.");
                errors = errors + 1;
            end

            if (done !== 1'b1) begin
                $display("[FAIL] done mismatch.");
                errors = errors + 1;
            end

            $display("==============================================");
            $display("");

        end
    endtask


    // ------------------------------------------------------------
    // Second test:
    // all-zero inference
    //
    // This verifies that a new start clears the previous result.
    // ------------------------------------------------------------

    task automatic run_case_zero;
        integer v;

        begin

            // done is intentionally sticky after vector 225.
            // It must remain asserted until the next start/reset.
            @(posedge clk);
            #1;

            if (done !== 1'b1) begin
                $display("[FAIL] done did not remain asserted after completion.");
                errors = errors + 1;
            end

            // --------------------------------------------
            // Start second inference.
            //
            // Starting a new inference must clear done.
            // --------------------------------------------

            start = 1'b1;
            feature_valid = 1'b0;
            feature_fire  = 1'b0;
            last_vector   = 1'b0;
            feature_bus   = 128'd0;

            @(posedge clk);
            #1;

            start = 1'b0;

            if (!busy) begin
                $display("[FAIL] Reducer did not restart.");
                errors = errors + 1;
            end

            if (done !== 1'b0) begin
                $display("[FAIL] done was not cleared by new start.");
                errors = errors + 1;
            end

            // --------------------------------------------
            // 225 all-zero vectors
            // --------------------------------------------

            for (v = 0; v < 225; v = v + 1) begin

                feature_bus   = 128'd0;
                feature_valid = 1'b1;
                feature_fire  = 1'b1;
                last_vector   = (v == 224);

                @(posedge clk);
                #1;

            end

            feature_valid = 1'b0;
            feature_fire  = 1'b0;
            last_vector   = 1'b0;
            feature_bus   = 128'd0;

            repeat (4) begin
                @(posedge clk);
                #1;
            end

            $display("");
            $display("==============================================");
            $display("ADAS REDUCER ZERO TEST");
            $display("==============================================");

            $display("[RTL] global_max     = %0d", global_max);
            $display("[RTL] activation_sum = %0d", activation_sum);
            $display("[RTL] active_count   = %0d", active_count);
            $display("[RTL] done           = %0d", done);

            if (global_max !== 8'd0) begin
                $display("[FAIL] zero-test global_max mismatch.");
                errors = errors + 1;
            end

            if (activation_sum !== 32'd0) begin
                $display("[FAIL] zero-test activation_sum mismatch.");
                errors = errors + 1;
            end

            if (active_count !== 32'd0) begin
                $display("[FAIL] zero-test active_count mismatch.");
                errors = errors + 1;
            end

            if (done !== 1'b1) begin
                $display("[FAIL] zero-test done mismatch.");
                errors = errors + 1;
            end

            if (busy !== 1'b0) begin
                $display("[FAIL] zero-test busy mismatch.");
                errors = errors + 1;
            end

            $display("==============================================");
            $display("");

        end
    endtask


    // ------------------------------------------------------------
    // Main test
    // ------------------------------------------------------------

    initial begin

        clk = 1'b0;

        resetn = 1'b0;

        start = 1'b0;
        feature_bus = 128'd0;
        feature_valid = 1'b0;
        feature_fire = 1'b0;
        last_vector = 1'b0;

        errors = 0;

        // Reset.
        repeat (3) @(posedge clk);
        #1;

        resetn = 1'b1;

        // --------------------------------------------------------
        // Test 1
        // --------------------------------------------------------

        run_case_pattern();

        // --------------------------------------------------------
        // Test 2
        // --------------------------------------------------------

        run_case_zero();

        // --------------------------------------------------------
        // Final result
        // --------------------------------------------------------

        $display("");
        $display("==============================================");

        if (errors == 0) begin
            $display("ADAS FEATURE REDUCER TEST PASSED");
        end
        else begin
            $display("ADAS FEATURE REDUCER TEST FAILED");
            $display("ERROR COUNT = %0d", errors);
        end

        $display("==============================================");
        $display("");

        $finish;

    end

endmodule
