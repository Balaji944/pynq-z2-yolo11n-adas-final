`timescale 1ns / 1ps

module yolo_conv_rom (
    input  logic [11:0] addr,
    output logic [31:0] data
);
    always_comb begin
        case (addr)
            12'd0: data = 32'h0000008B; // .insn r 0x0B, 0, 0, x1, x0, x0  (yolo.recv_pkt)
            12'd1: data = 32'h0000200B; // .insn r 0x0B, 2, 0, x0, x0, x0  (yolo.run_conv)
            12'd2: data = 32'h0000310B; // .insn r 0x0B, 3, 0, x2, x0, x0  (yolo.send_out)
            12'd3: data = 32'hFF5FF06F; // jal x0, -12 (loop next conv tile)
            default: data = 32'h00000013;
        endcase
    end
endmodule