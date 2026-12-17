`timescale 1ns / 1ps

module rgb_yolo_rom (
    input  logic [11:0] addr,
    output logic [31:0] data
);
    always_comb begin
        case (addr)
            12'd0: data = 32'h0000008B;
            12'd1: data = 32'h10040137;
            12'd2: data = 32'hF4E10113;
            12'd3: data = 32'h00000193;
            12'd4: data = 32'h0031100B;
            12'd5: data = 32'h0000200B;
            12'd6: data = 32'h20104137;
            12'd7: data = 32'h09A10113;
            12'd8: data = 32'h001001B7;
            12'd9: data = 32'h09018193;
            12'd10: data = 32'h0031100B;
            12'd11: data = 32'h0000200B;
            12'd12: data = 32'h30202137;
            12'd13: data = 32'h06910113;
            12'd14: data = 32'h003001B7;
            12'd15: data = 32'h51018193;
            12'd16: data = 32'h0031100B;
            12'd17: data = 32'h0000200B;
            12'd18: data = 32'h40302137;
            12'd19: data = 32'h09A10113;
            12'd20: data = 32'h006011B7;
            12'd21: data = 32'h29018193;
            12'd22: data = 32'h0031100B;
            12'd23: data = 32'h0000200B;
            12'd24: data = 32'h40401137;
            12'd25: data = 32'h06910113;
            12'd26: data = 32'h00A031B7;
            12'd27: data = 32'hD9018193;
            12'd28: data = 32'h0031100B;
            12'd29: data = 32'h0000200B;
            12'd30: data = 32'h12401137;
            12'd31: data = 32'h0D110113;
            12'd32: data = 32'h00E051B7;
            12'd33: data = 32'h19018193;
            12'd34: data = 32'h0031100B;
            12'd35: data = 32'h0000200B;
            12'd36: data = 32'h0000320B;
            12'd37: data = 32'hF6DFF06F;
            default: data = 32'h00000013;
        endcase
    end
endmodule
