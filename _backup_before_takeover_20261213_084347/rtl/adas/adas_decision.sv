`timescale 1ns / 1ps

// ============================================================
// ADAS Decision Engine
//
// enable_mask:
//   bit 0 = global_max criterion
//   bit 1 = activation_sum criterion
//   bit 2 = active_count criterion
//
// reason:
//   bit 0 = global_max threshold reached
//   bit 1 = activation_sum threshold reached
//   bit 2 = active_count threshold reached
//
// decision / alert:
//   0 = NORMAL
//   1 = ALERT
//
// Any enabled criterion reaching or exceeding its threshold
// causes an ALERT.
// ============================================================

module adas_decision (

    input  logic [7:0]  global_max,
    input  logic [31:0] activation_sum,
    input  logic [31:0] active_count,

    input  logic [7:0]  max_threshold,
    input  logic [31:0] sum_threshold,
    input  logic [31:0] active_threshold,

    input  logic [2:0] enable_mask,

    output logic       decision,
    output logic       alert,
    output logic [2:0] reason

);

    logic max_hit;
    logic sum_hit;
    logic active_hit;

    always_comb begin

        max_hit =
            enable_mask[0] &&
            (global_max >= max_threshold);

        sum_hit =
            enable_mask[1] &&
            (activation_sum >= sum_threshold);

        active_hit =
            enable_mask[2] &&
            (active_count >= active_threshold);

        reason[0] = max_hit;
        reason[1] = sum_hit;
        reason[2] = active_hit;

        alert =
            max_hit ||
            sum_hit ||
            active_hit;

        decision = alert;

    end

endmodule
