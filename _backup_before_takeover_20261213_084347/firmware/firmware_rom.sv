`timescale 1ns / 1ps

module firmware_rom (
    input logic [11:0] addr,
    output logic [31:0] data
);

    always_comb begin
        case (addr)
            12'd0: data = 32'h00004117;
            12'd1: data = 32'h00010113;
            12'd2: data = 32'h00000097;
            12'd3: data = 32'h00c080e7;
            12'd4: data = 32'h0000006f;
            12'd5: data = 32'h00003737;
            12'd6: data = 32'h00000793;
            12'd7: data = 32'h02400613;
            12'd8: data = 32'h00072683;
            12'd9: data = 32'h00f6800b;
            12'd10: data = 32'h00178793;
            12'd11: data = 32'h00470713;
            12'd12: data = 32'hfec798e3;
            12'd13: data = 32'h000027b7;
            12'd14: data = 32'h0007a00b;
            12'd15: data = 32'h00001637;
            12'd16: data = 32'h40060613;
            12'd17: data = 32'h00001737;
            12'd18: data = 32'h00072783;
            12'd19: data = 32'h0ff7f693;
            12'd20: data = 32'h0006900b;
            12'd21: data = 32'h0087d693;
            12'd22: data = 32'h0ff6f693;
            12'd23: data = 32'h0006900b;
            12'd24: data = 32'h0107d693;
            12'd25: data = 32'h0ff6f693;
            12'd26: data = 32'h0006900b;
            12'd27: data = 32'h0187d793;
            12'd28: data = 32'h0007900b;
            12'd29: data = 32'h00470713;
            12'd30: data = 32'hfcc718e3;
            12'd31: data = 32'h0000378b;
            12'd32: data = 32'h0017f793;
            12'd33: data = 32'hfe078ce3;
            12'd34: data = 32'h00000013;
            12'd35: data = 32'h00000013;
            12'd36: data = 32'hff9ff06f;
            default: data = 32'h00000013;
        endcase
    end

endmodule
