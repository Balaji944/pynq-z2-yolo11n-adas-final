`timescale 1ns / 1ps

// Board-neutral four-digit seven-segment multiplex driver.
// Segment and anode polarity are parameters because board wiring varies.
module sevenseg_4digit #(
    parameter integer REFRESH_COUNTER_BITS = 16,
    parameter integer SEG_ACTIVE_LOW = 1,
    parameter integer AN_ACTIVE_LOW = 1
)(
    input  logic       clk,
    input  logic       resetn,
    input  logic [7:0] value,
    output logic [6:0] seg,  // seg[0]=a, seg[1]=b, ... seg[6]=g
    output logic [3:0] an,   // digit enables
    output logic       dp
);
    logic [REFRESH_COUNTER_BITS-1:0] refresh_counter;
    logic [3:0] ones, tens, hundreds, thousands;
    logic [3:0] selected_digit;
    logic [3:0] an_active_high;
    logic [6:0] seg_active_high;
    integer temp_value;

    always_ff @(posedge clk or negedge resetn) begin
        if (!resetn)
            refresh_counter <= '0;
        else
            refresh_counter <= refresh_counter + 1'b1;
    end

    // The current CNN workload has at most 225 output vectors.
    // Show the accepted-vector count in decimal (e.g. 0225 at completion).
    always_comb begin
        temp_value = value;
        ones       = temp_value % 10;
        temp_value = temp_value / 10;
        tens       = temp_value % 10;
        temp_value = temp_value / 10;
        hundreds   = temp_value % 10;
        temp_value = temp_value / 10;
        thousands  = temp_value % 10;
    end

    always_comb begin
        case (refresh_counter[REFRESH_COUNTER_BITS-1 -: 2])
            2'b00: begin
                selected_digit = ones;
                an_active_high = 4'b0001;
            end
            2'b01: begin
                selected_digit = tens;
                an_active_high = 4'b0010;
            end
            2'b10: begin
                selected_digit = hundreds;
                an_active_high = 4'b0100;
            end
            default: begin
                selected_digit = thousands;
                an_active_high = 4'b1000;
            end
        endcase

        // Bit order follows Digilent Basys 3 XDC: seg[0]=CA(a) through
        // seg[6]=CG(g). These patterns are the reverse of {a,b,c,d,e,f,g}.
        case (selected_digit)
            4'd0: seg_active_high = 7'b0111111;
            4'd1: seg_active_high = 7'b0000110;
            4'd2: seg_active_high = 7'b1011011;
            4'd3: seg_active_high = 7'b1001111;
            4'd4: seg_active_high = 7'b1100110;
            4'd5: seg_active_high = 7'b1101101;
            4'd6: seg_active_high = 7'b1111101;
            4'd7: seg_active_high = 7'b0000111;
            4'd8: seg_active_high = 7'b1111111;
            4'd9: seg_active_high = 7'b1101111;
            default: seg_active_high = 7'b1000000;
        endcase

        if (SEG_ACTIVE_LOW != 0) begin
            seg = ~seg_active_high;
            dp  = 1'b1; // inactive on active-low segment boards
        end
        else begin
            seg = seg_active_high;
            dp  = 1'b0;
        end

        an = (AN_ACTIVE_LOW != 0) ? ~an_active_high : an_active_high;
    end
endmodule
