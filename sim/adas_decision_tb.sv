`timescale 1ns / 1ps

module adas_decision_tb;

    logic [7:0]  global_max;
    logic [31:0] activation_sum;
    logic [31:0] active_count;

    logic [7:0]  max_threshold;
    logic [31:0] sum_threshold;
    logic [31:0] active_threshold;

    logic [2:0] enable_mask;

    wire decision;
    wire alert;
    wire [2:0] reason;

    integer errors;

    adas_decision dut (

        .global_max       (global_max),
        .activation_sum   (activation_sum),
        .active_count     (active_count),

        .max_threshold    (max_threshold),
        .sum_threshold    (sum_threshold),
        .active_threshold (active_threshold),

        .enable_mask      (enable_mask),

        .decision         (decision),
        .alert            (alert),
        .reason           (reason)

    );

    task automatic clear_inputs;
        begin
            global_max       = 8'd0;
            activation_sum   = 32'd0;
            active_count     = 32'd0;

            max_threshold    = 8'd200;
            sum_threshold    = 32'd400000;
            active_threshold = 32'd3000;

            enable_mask      = 3'b111;
        end
    endtask

    task automatic check_case;
        input [255:0] name;
        input         expected_decision;
        input [2:0]   expected_reason;

        begin

            #1;

            $display(
                "[TEST] %0s | decision=%0d reason=%03b",
                name,
                decision,
                reason
            );

            if (decision !== expected_decision) begin
                $display(
                    "[FAIL] %0s: decision expected %0d got %0d",
                    name,
                    expected_decision,
                    decision
                );
                errors = errors + 1;
            end

            if (alert !== expected_decision) begin
                $display(
                    "[FAIL] %0s: alert mismatch",
                    name
                );
                errors = errors + 1;
            end

            if (reason !== expected_reason) begin
                $display(
                    "[FAIL] %0s: reason expected %03b got %03b",
                    name,
                    expected_reason,
                    reason
                );
                errors = errors + 1;
            end

        end
    endtask

    initial begin

        errors = 0;

        clear_inputs();

        $display("");
        $display("==============================================");
        $display("ADAS DECISION ENGINE TEST");
        $display("==============================================");
        $display("");

        // --------------------------------------------------------
        // 1. Normal
        // --------------------------------------------------------

        global_max     = 8'd100;
        activation_sum = 32'd100000;
        active_count   = 32'd1000;

        check_case(
            "NORMAL",
            1'b0,
            3'b000
        );

        // --------------------------------------------------------
        // 2. Maximum criterion
        // --------------------------------------------------------

        global_max     = 8'd200;
        activation_sum = 32'd100000;
        active_count   = 32'd1000;

        check_case(
            "MAX ALERT",
            1'b1,
            3'b001
        );

        // --------------------------------------------------------
        // 3. Sum criterion
        // --------------------------------------------------------

        global_max     = 8'd100;
        activation_sum = 32'd400000;
        active_count   = 32'd1000;

        check_case(
            "SUM ALERT",
            1'b1,
            3'b010
        );

        // --------------------------------------------------------
        // 4. Activity criterion
        // --------------------------------------------------------

        global_max     = 8'd100;
        activation_sum = 32'd100000;
        active_count   = 32'd3000;

        check_case(
            "ACTIVITY ALERT",
            1'b1,
            3'b100
        );

        // --------------------------------------------------------
        // 5. Multiple criteria
        // --------------------------------------------------------

        global_max     = 8'd250;
        activation_sum = 32'd450000;
        active_count   = 32'd3200;

        check_case(
            "MULTI CRITERIA ALERT",
            1'b1,
            3'b111
        );

        // --------------------------------------------------------
        // 6. MAX disabled
        // --------------------------------------------------------

        global_max     = 8'd255;
        activation_sum = 32'd100000;
        active_count   = 32'd1000;
        enable_mask    = 3'b110;

        check_case(
            "MAX DISABLED",
            1'b0,
            3'b000
        );

        // --------------------------------------------------------
        // 7. SUM disabled, activity enabled
        // --------------------------------------------------------

        global_max     = 8'd100;
        activation_sum = 32'd500000;
        active_count   = 32'd3500;
        enable_mask    = 3'b101;

        check_case(
            "SUM DISABLED",
            1'b1,
            3'b100
        );

        // --------------------------------------------------------
        // 8. All disabled
        // --------------------------------------------------------

        global_max     = 8'd255;
        activation_sum = 32'd500000;
        active_count   = 32'd3500;
        enable_mask    = 3'b000;

        check_case(
            "ALL DISABLED",
            1'b0,
            3'b000
        );

        // --------------------------------------------------------
        // 9. Equality boundary
        // --------------------------------------------------------

        clear_inputs();

        global_max = 8'd200;

        check_case(
            "MAX EQUALITY",
            1'b1,
            3'b001
        );

        // --------------------------------------------------------
        // Final result
        // --------------------------------------------------------

        $display("");
        $display("==============================================");

        if (errors == 0) begin
            $display("ADAS DECISION ENGINE TEST PASSED");
        end
        else begin
            $display("ADAS DECISION ENGINE TEST FAILED");
            $display("ERROR COUNT = %0d", errors);
        end

        $display("==============================================");
        $display("");

        $finish;

    end

endmodule
