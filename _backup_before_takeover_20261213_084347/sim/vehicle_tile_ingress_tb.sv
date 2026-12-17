`timescale 1ns / 1ps

module vehicle_tile_ingress_tb;
    logic clk=0,resetn=0,uart_rx=1,write_bank=1;
    logic pixel_we,pixel_bank;
    logic [14:0] pixel_addr;
    logic [7:0] pixel_data;
    logic [15:0] frame_sequence,image_width,image_height,tile_index,tile_count,tile_x,tile_y;
    logic packet_start,tile_valid,packet_error;
    logic [7:0] payload[0:17];
    logic [15:0] crc;
    integer write_count=0;

    always #5 clk=~clk;
    vehicle_tile_ingress #(.TILE_PIXELS(4),.CLOCKS_PER_BIT(8)) dut (
        .clk(clk),.resetn(resetn),.uart_rx(uart_rx),.write_bank(write_bank),
        .pixel_we(pixel_we),.pixel_bank(pixel_bank),.pixel_addr(pixel_addr),.pixel_data(pixel_data),
        .frame_sequence(frame_sequence),.image_width(image_width),.image_height(image_height),
        .tile_index(tile_index),.tile_count(tile_count),.tile_x(tile_x),.tile_y(tile_y),
        .packet_start(packet_start),.tile_valid(tile_valid),.packet_error(packet_error)
    );

    function automatic [15:0] crc_byte(input [15:0] c_in,input [7:0] value);
        reg [15:0] c;
        integer k;
        begin
            c=c_in^{value,8'h00};
            for(k=0;k<8;k=k+1)c=c[15]?((c<<1)^16'h1021):(c<<1);
            crc_byte=c;
        end
    endfunction

    task automatic send_byte(input [7:0] value);
        integer bitnum;
        begin
            uart_rx=0; repeat(8) @(posedge clk);
            for(bitnum=0;bitnum<8;bitnum=bitnum+1) begin
                uart_rx=value[bitnum]; repeat(8) @(posedge clk);
            end
            uart_rx=1; repeat(8) @(posedge clk);
        end
    endtask

    always @(posedge clk) begin
        if(pixel_we) begin
            if(pixel_addr!==write_count[14:0]) $fatal(1,"pixel address mismatch at %0d",write_count);
            if(pixel_bank!==1'b1) $fatal(1,"tile was assigned to the wrong ping-pong bank");
            write_count=write_count+1;
        end
        if(packet_error) $fatal(1,"receiver reported a packet error");
    end

    initial begin
        repeat(5) @(posedge clk); resetn=1; repeat(5) @(posedge clk);
        payload[0]=8'h54;payload[1]=8'h49;payload[2]=8'h4c;payload[3]=8'h31;
        payload[4]=8'h01;payload[5]=8'h00;
        payload[6]=8'ha0;payload[7]=8'h00;payload[8]=8'ha0;payload[9]=8'h00;
        payload[10]=8'h02;payload[11]=8'h00;payload[12]=8'h03;payload[13]=8'h00;
        payload[14]=8'h20;payload[15]=8'h00;payload[16]=8'h40;payload[17]=8'h00;
        crc=16'hffff;
        for(integer i=4;i<18;i=i+1)crc=crc_byte(crc,payload[i]);
        crc=crc_byte(crc,8'h10);crc=crc_byte(crc,8'h20);
        crc=crc_byte(crc,8'h30);crc=crc_byte(crc,8'h40);
        for(integer j=0;j<18;j=j+1)send_byte(payload[j]);
        send_byte(8'h10);send_byte(8'h20);send_byte(8'h30);send_byte(8'h40);
        send_byte(crc[7:0]);send_byte(crc[15:8]);
        wait(tile_valid); #1;
        if(write_count!=4)$fatal(1,"expected 4 pixels, got %0d",write_count);
        if(frame_sequence!=1||image_width!=160||image_height!=160||tile_index!=2||tile_count!=3||tile_x!=32||tile_y!=64)
            $fatal(1,"decoded tile header mismatch");
        $display("PASS: TIL1 packet CRC, metadata, ping-pong bank, and pixels");
        $finish;
    end
    initial begin #2000000;$fatal(1,"timeout");end
endmodule
