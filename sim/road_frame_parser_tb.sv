`timescale 1ns / 1ps

module road_frame_parser_tb;
    logic clk = 0;
    logic resetn = 0;
    logic [7:0] rx_data = 0;
    logic rx_valid = 0;
    logic pixel_write;
    logic [1:0] pixel_addr;
    logic [7:0] pixel_data;
    logic [15:0] frame_sequence;
    logic frame_done;
    logic packet_error;
    integer writes = 0;
    integer done_count = 0;

    always #5 clk = ~clk;

    road_frame_parser #(.FRAME_BYTES(4), .ADDR_WIDTH(2)) dut (
        .clk(clk), .resetn(resetn), .rx_data(rx_data), .rx_valid(rx_valid),
        .pixel_write(pixel_write), .pixel_addr(pixel_addr), .pixel_data(pixel_data),
        .frame_sequence(frame_sequence), .frame_done(frame_done), .packet_error(packet_error)
    );

    always @(posedge clk) begin
        if (pixel_write) begin
            case (writes)
                0: if (pixel_addr !== 0 || pixel_data !== 8'h01) $fatal(1, "pixel 0 mismatch");
                1: if (pixel_addr !== 1 || pixel_data !== 8'h02) $fatal(1, "pixel 1 mismatch");
                2: if (pixel_addr !== 2 || pixel_data !== 8'h03) $fatal(1, "pixel 2 mismatch");
                3: if (pixel_addr !== 3 || pixel_data !== 8'h04) $fatal(1, "pixel 3 mismatch");
                default: $fatal(1, "too many pixel writes");
            endcase
            writes <= writes + 1;
        end
        if (frame_done) done_count <= done_count + 1;
        if (packet_error) $fatal(1, "valid CRC rejected");
    end

    task automatic send_byte(input logic [7:0] value);
        begin
            @(negedge clk); rx_data = value; rx_valid = 1;
            @(negedge clk); rx_valid = 0;
        end
    endtask

    initial begin
        repeat (3) @(negedge clk);
        resetn = 1;
        send_byte(8'h49); send_byte(8'h4D); send_byte(8'h47); send_byte(8'h31);
        send_byte(8'h34); send_byte(8'h12); // sequence 0x1234
        send_byte(8'h01); send_byte(8'h02); send_byte(8'h03); send_byte(8'h04);
        send_byte(8'hC3); send_byte(8'h89); // CRC-16/CCITT-FALSE = 0x89C3
        repeat (3) @(negedge clk);
        if (writes != 4) $fatal(1, "expected 4 pixels, got %0d", writes);
        if (frame_sequence !== 16'h1234) $fatal(1, "sequence mismatch: %04X", frame_sequence);
        if (done_count != 1) $fatal(1, "expected one completed frame, got %0d", done_count);
        $display("ROAD FRAME PARSER TEST PASSED");
        $finish;
    end
endmodule
