`timescale 1ns / 1ps

module cnn_accel_regs (
    input  logic        clk,
    input  logic        resetn,

    // Simple memory-mapped register interface
    input  logic        valid,
    input  logic        write,
    input  logic [7:0]  addr,
    input  logic [31:0] wdata,
    input  logic [3:0]  wstrb,

    output logic [31:0] rdata,
    output logic        ready,

    // Accelerator status inputs
    input  logic        accel_busy,
    input  logic        accel_done,
    input  logic        accel_error,

    // Control outputs
    output logic        accel_start,

    // Configuration outputs
    output logic [31:0] input_addr,
    output logic [31:0] weight_addr,
    output logic [31:0] output_addr,

    output logic [15:0] input_width,
    output logic [15:0] input_height,
    output logic [15:0] input_channels,
    output logic [15:0] output_channels,

    output logic [7:0]  kernel_size,
    output logic [7:0]  stride
,

    // ADAS configuration
    output logic [7:0]  adas_max_threshold,
    output logic [31:0] adas_sum_threshold,
    output logic [31:0] adas_active_threshold,
    output logic [2:0]  adas_enable_mask,

    // ADAS results
    input logic         adas_busy,
    input logic         adas_done,
    input logic [7:0]   adas_global_max,
    input logic [31:0]  adas_activation_sum,
    input logic [31:0]  adas_active_count,
    input logic         adas_decision,
    input logic [2:0]   adas_reason
);

    // --------------------------------------------------------
    // Register addresses
    // --------------------------------------------------------
    localparam logic [7:0] REG_CONTROL         = 8'h00;
    localparam logic [7:0] REG_STATUS          = 8'h04;
    localparam logic [7:0] REG_INPUT_ADDR      = 8'h08;
    localparam logic [7:0] REG_WEIGHT_ADDR     = 8'h0C;
    localparam logic [7:0] REG_OUTPUT_ADDR     = 8'h10;
    localparam logic [7:0] REG_INPUT_WIDTH     = 8'h14;
    localparam logic [7:0] REG_INPUT_HEIGHT    = 8'h18;
    localparam logic [7:0] REG_INPUT_CHANNELS  = 8'h1C;
    localparam logic [7:0] REG_OUTPUT_CHANNELS = 8'h20;
    localparam logic [7:0] REG_KERNEL_SIZE     = 8'h24;
    localparam logic [7:0] REG_STRIDE          = 8'h28;

    

    // ADAS configuration
    localparam logic [7:0] REG_ADAS_MAX_THRESHOLD    = 8'h30;
    localparam logic [7:0] REG_ADAS_SUM_THRESHOLD    = 8'h34;
    localparam logic [7:0] REG_ADAS_ACTIVE_THRESHOLD = 8'h38;
    localparam logic [7:0] REG_ADAS_ENABLE_MASK      = 8'h3C;

    // ADAS results
    localparam logic [7:0] REG_ADAS_GLOBAL_MAX       = 8'h40;
    localparam logic [7:0] REG_ADAS_ACTIVATION_SUM   = 8'h44;
    localparam logic [7:0] REG_ADAS_ACTIVE_COUNT     = 8'h48;
    localparam logic [7:0] REG_ADAS_DECISION         = 8'h4C;
    localparam logic [7:0] REG_ADAS_REASON           = 8'h50;
    localparam logic [7:0] REG_ADAS_STATUS           = 8'h54;
// --------------------------------------------------------
    // Bus always completes in one cycle.
    // --------------------------------------------------------
    assign ready = valid;

    // --------------------------------------------------------
    // Write detection
    // --------------------------------------------------------
    wire reg_write = valid && write && (|wstrb);

    // --------------------------------------------------------
    // Registers
    // --------------------------------------------------------
    always_ff @(posedge clk) begin
        if (!resetn) begin
            accel_start    <= 1'b0;

            input_addr     <= 32'd0;
            weight_addr    <= 32'd0;
            output_addr    <= 32'd0;

            input_width    <= 16'd0;
            input_height   <= 16'd0;

            input_channels <= 16'd0;
            output_channels <= 16'd0;

            kernel_size    <= 8'd3;
            stride         <= 8'd1;
        

            adas_max_threshold    <= 8'd200;
            adas_sum_threshold    <= 32'd400000;
            adas_active_threshold <= 32'd3000;
            adas_enable_mask      <= 3'b111;
end
        else begin
            // START is a pulse.
            accel_start <= 1'b0;

            if (reg_write) begin
                case (addr)

                    REG_CONTROL: begin
                        if (wstrb[0] && wdata[0])
                            accel_start <= 1'b1;
                    end

                    REG_INPUT_ADDR: begin
                        if (wstrb[0]) input_addr[7:0]   <= wdata[7:0];
                        if (wstrb[1]) input_addr[15:8]  <= wdata[15:8];
                        if (wstrb[2]) input_addr[23:16] <= wdata[23:16];
                        if (wstrb[3]) input_addr[31:24] <= wdata[31:24];
                    end

                    REG_WEIGHT_ADDR: begin
                        if (wstrb[0]) weight_addr[7:0]   <= wdata[7:0];
                        if (wstrb[1]) weight_addr[15:8]  <= wdata[15:8];
                        if (wstrb[2]) weight_addr[23:16] <= wdata[23:16];
                        if (wstrb[3]) weight_addr[31:24] <= wdata[31:24];
                    end

                    REG_OUTPUT_ADDR: begin
                        if (wstrb[0]) output_addr[7:0]   <= wdata[7:0];
                        if (wstrb[1]) output_addr[15:8]  <= wdata[15:8];
                        if (wstrb[2]) output_addr[23:16] <= wdata[23:16];
                        if (wstrb[3]) output_addr[31:24] <= wdata[31:24];
                    end

                    REG_INPUT_WIDTH: begin
                        if (wstrb[0]) input_width[7:0]  <= wdata[7:0];
                        if (wstrb[1]) input_width[15:8] <= wdata[15:8];
                    end

                    REG_INPUT_HEIGHT: begin
                        if (wstrb[0]) input_height[7:0]  <= wdata[7:0];
                        if (wstrb[1]) input_height[15:8] <= wdata[15:8];
                    end

                    REG_INPUT_CHANNELS: begin
                        if (wstrb[0]) input_channels[7:0]  <= wdata[7:0];
                        if (wstrb[1]) input_channels[15:8] <= wdata[15:8];
                    end

                    REG_OUTPUT_CHANNELS: begin
                        if (wstrb[0]) output_channels[7:0]  <= wdata[7:0];
                        if (wstrb[1]) output_channels[15:8] <= wdata[15:8];
                    end

                    REG_KERNEL_SIZE: begin
                        if (wstrb[0])
                            kernel_size <= wdata[7:0];
                    end

                    REG_STRIDE: begin
                        if (wstrb[0])
                            stride <= wdata[7:0];
                    end

                    

                    REG_ADAS_MAX_THRESHOLD: begin
                        if (wstrb[0])
                            adas_max_threshold <= wdata[7:0];
                    end

                    REG_ADAS_SUM_THRESHOLD: begin
                        if (wstrb[0])
                            adas_sum_threshold[7:0] <= wdata[7:0];

                        if (wstrb[1])
                            adas_sum_threshold[15:8] <= wdata[15:8];

                        if (wstrb[2])
                            adas_sum_threshold[23:16] <= wdata[23:16];

                        if (wstrb[3])
                            adas_sum_threshold[31:24] <= wdata[31:24];
                    end

                    REG_ADAS_ACTIVE_THRESHOLD: begin
                        if (wstrb[0])
                            adas_active_threshold[7:0] <= wdata[7:0];

                        if (wstrb[1])
                            adas_active_threshold[15:8] <= wdata[15:8];

                        if (wstrb[2])
                            adas_active_threshold[23:16] <= wdata[23:16];

                        if (wstrb[3])
                            adas_active_threshold[31:24] <= wdata[31:24];
                    end

                    REG_ADAS_ENABLE_MASK: begin
                        if (wstrb[0])
                            adas_enable_mask <= wdata[2:0];
                    end
default: begin
                    end
                endcase
            end
        end
    end

    // --------------------------------------------------------
    // Read mux
    // --------------------------------------------------------
    always_comb begin
        rdata = 32'd0;

        case (addr)

            REG_CONTROL: begin
                rdata[0] = accel_start;
            end

            REG_STATUS: begin
                rdata[0] = accel_busy;
                rdata[1] = accel_done;
                rdata[2] = accel_error;
            end

            REG_INPUT_ADDR:
                rdata = input_addr;

            REG_WEIGHT_ADDR:
                rdata = weight_addr;

            REG_OUTPUT_ADDR:
                rdata = output_addr;

            REG_INPUT_WIDTH:
                rdata = {16'd0, input_width};

            REG_INPUT_HEIGHT:
                rdata = {16'd0, input_height};

            REG_INPUT_CHANNELS:
                rdata = {16'd0, input_channels};

            REG_OUTPUT_CHANNELS:
                rdata = {16'd0, output_channels};

            REG_KERNEL_SIZE:
                rdata = {24'd0, kernel_size};

            REG_STRIDE:
                rdata = {24'd0, stride};

            

            REG_ADAS_MAX_THRESHOLD:
                rdata = {24'd0, adas_max_threshold};

            REG_ADAS_SUM_THRESHOLD:
                rdata = adas_sum_threshold;

            REG_ADAS_ACTIVE_THRESHOLD:
                rdata = adas_active_threshold;

            REG_ADAS_ENABLE_MASK:
                rdata = {29'd0, adas_enable_mask};

            REG_ADAS_GLOBAL_MAX:
                rdata = {24'd0, adas_global_max};

            REG_ADAS_ACTIVATION_SUM:
                rdata = adas_activation_sum;

            REG_ADAS_ACTIVE_COUNT:
                rdata = adas_active_count;

            REG_ADAS_DECISION:
                rdata[0] = adas_decision;

            REG_ADAS_REASON:
                rdata[2:0] = adas_reason;

            REG_ADAS_STATUS: begin
                rdata[0] = adas_busy;
                rdata[1] = adas_done;
            end
default:
                rdata = 32'd0;

        endcase
    end

endmodule
