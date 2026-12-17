`timescale 1ns / 1ps

module rv32i_core (
    input  logic clk,
    input  logic resetn,

    // ========================================================
    // Instruction bus
    // ========================================================
    output logic        imem_valid,
    output logic [31:0] imem_addr,
    input  logic [31:0] imem_rdata,
    input  logic        imem_ready,

    // ========================================================
    // Data bus
    // ========================================================
    output logic        dmem_valid,
    output logic        dmem_write,
    output logic [31:0] dmem_addr,
    output logic [31:0] dmem_wdata,
    output logic [3:0]  dmem_wstrb,

    input  logic [31:0] dmem_rdata,
    input  logic        dmem_ready,

    // ========================================================
    // Debug
    // ========================================================
    output logic [31:0] debug_pc,
    output logic [31:0] debug_instruction,
    output logic [31:0] debug_x1,
    output logic [31:0] debug_x2,
    output logic [31:0] debug_x3,

    // ========================================================
    // Custom CNN Instruction Interface
    // ========================================================
    output logic        cnn_cmd_valid,
    output logic [2:0]  cnn_funct3,
    output logic [31:0] cnn_rs1_data,
    output logic [31:0] cnn_rs2_data,
    input  logic [31:0] cnn_rd_data,
    input  logic        cnn_ready
);

    // ========================================================
    // Registers
    // ========================================================
    logic [31:0] regs [0:31];

    logic [31:0] pc;
    logic [31:0] instruction;

    logic [4:0] load_rd;

    // ========================================================
    // FSM
    // ========================================================
    localparam ST_FETCH      = 3'd0;
    localparam ST_EXECUTE    = 3'd1;
    localparam ST_LOAD_WAIT  = 3'd2;
    localparam ST_STORE_WAIT = 3'd3;
    localparam ST_BRANCH     = 3'd4;

    logic [2:0] state;
    logic branch_taken;
    logic [31:0] branch_target;
    logic [31:0] dmem_addr_reg;
    logic [31:0] dmem_wdata_reg;
    logic [3:0]  dmem_wstrb_reg;

    // One-cycle writeback buffer.  This isolates the shared 32-bit result bus
    // from the instruction decode/execute cone and reduces its same-cycle fanout.
    logic        wb_valid;
    logic [4:0]  wb_addr;
    logic [31:0] wb_data;

    // ========================================================
    // Instruction fields
    // ========================================================
    wire [6:0] opcode = instruction[6:0];
    wire [4:0] rd     = instruction[11:7];
    wire [2:0] funct3 = instruction[14:12];
    wire [4:0] rs1    = instruction[19:15];
    wire [4:0] rs2    = instruction[24:20];
    wire [6:0] funct7 = instruction[31:25];

    wire [31:0] rs1_data = (rs1 == 0) ? 32'd0 : regs[rs1];
    wire [31:0] rs2_data = (rs2 == 0) ? 32'd0 : regs[rs2];

    // ========================================================
    // Immediate generators
    // ========================================================
    wire [31:0] imm_i = {{20{instruction[31]}}, instruction[31:20]};
    wire [31:0] imm_s = {{20{instruction[31]}}, instruction[31:25], instruction[11:7]};
    wire [31:0] imm_b = {{19{instruction[31]}}, instruction[31], instruction[7], instruction[30:25], instruction[11:8], 1'b0};
    wire [31:0] imm_u = {instruction[31:12], 12'd0};
    wire [31:0] imm_j = {{11{instruction[31]}}, instruction[31], instruction[19:12], instruction[20], instruction[30:21], 1'b0};
    wire [31:0] pc_plus4 = pc + 32'd4;

    // ========================================================
    // Debug outputs
    // ========================================================
    assign debug_pc = pc;
    assign debug_instruction = instruction;
    assign debug_x1 = regs[1];
    assign debug_x2 = regs[2];
    assign debug_x3 = regs[3];

    // ========================================================
    // Combinational Outputs (Bus & CNN)
    // ========================================================
    always_comb begin
        imem_valid = 1'b0;
        imem_addr  = pc;

        dmem_valid = 1'b0;
        dmem_write = 1'b0;
        dmem_addr  = 32'd0;
        dmem_wdata = 32'd0;
        dmem_wstrb = 4'b0000;

        cnn_cmd_valid = 1'b0;
        cnn_funct3    = 3'd0;
        cnn_rs1_data  = 32'd0;
        cnn_rs2_data  = 32'd0;

        case (state)
            ST_FETCH: begin
                imem_valid = 1'b1;
                imem_addr  = pc;
            end

            ST_EXECUTE: begin
                if (opcode == 7'b0001011) begin
                    cnn_cmd_valid = 1'b1;
                    cnn_funct3    = funct3;
                    cnn_rs1_data  = rs1_data;
                    cnn_rs2_data  = rs2_data;
                end
            end

            ST_LOAD_WAIT: begin
                dmem_valid = 1'b1;
                dmem_write = 1'b0;
                dmem_addr  = dmem_addr_reg;
            end

            ST_STORE_WAIT: begin
                dmem_valid = 1'b1;
                dmem_write = 1'b1;
                dmem_addr  = dmem_addr_reg;
                dmem_wdata = dmem_wdata_reg;
                dmem_wstrb = dmem_wstrb_reg;
            end
            default: ;
        endcase
    end


    // ========================================================
    // Centralized register-file write decoder and write port
    // ========================================================
    logic        rf_we;
    logic [4:0]  rf_waddr;
    logic [31:0] rf_wdata;

    always_comb begin
        rf_we    = 1'b0;
        rf_waddr = 5'd0;
        rf_wdata = 32'd0;

        if (state == ST_EXECUTE) begin
            case (opcode)
                7'b0110111: begin // LUI
                    if (rd != 0) begin rf_we=1'b1; rf_waddr=rd; rf_wdata=imm_u; end
                end
                7'b0010111: begin // AUIPC
                    if (rd != 0) begin rf_we=1'b1; rf_waddr=rd; rf_wdata=pc + imm_u; end
                end
                7'b1101111: begin // JAL
                    if (rd != 0) begin rf_we=1'b1; rf_waddr=rd; rf_wdata=pc + 32'd4; end
                end
                7'b1100111: begin // JALR
                    if ((funct3 == 3'b000) && (rd != 0)) begin
                        rf_we=1'b1; rf_waddr=rd; rf_wdata=pc + 32'd4;
                    end
                end
                7'b0010011: begin // OP-IMM
                    if (rd != 0) begin
                        case (funct3)
                            3'b000: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data + imm_i; end
                            3'b010: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=($signed(rs1_data) < $signed(imm_i)); end
                            3'b011: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=(rs1_data < imm_i); end
                            3'b100: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data ^ imm_i; end
                            3'b110: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data | imm_i; end
                            3'b111: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data & imm_i; end
                            3'b001: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data << instruction[24:20]; end
                            3'b101: begin
                                rf_we=1'b1; rf_waddr=rd;
                                rf_wdata = instruction[30] ?
                                    ($signed(rs1_data) >>> instruction[24:20]) :
                                    (rs1_data >> instruction[24:20]);
                            end
                            default: ;
                        endcase
                    end
                end
                7'b0110011: begin // OP
                    if (rd != 0) begin
                        case (funct3)
                            3'b000: begin
                                rf_we=1'b1; rf_waddr=rd;
                                rf_wdata = (funct7 == 7'b0100000) ?
                                    (rs1_data - rs2_data) : (rs1_data + rs2_data);
                            end
                            3'b001: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data << rs2_data[4:0]; end
                            3'b010: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=($signed(rs1_data) < $signed(rs2_data)); end
                            3'b011: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=(rs1_data < rs2_data); end
                            3'b100: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data ^ rs2_data; end
                            3'b101: begin
                                rf_we=1'b1; rf_waddr=rd;
                                rf_wdata = (funct7 == 7'b0100000) ?
                                    ($signed(rs1_data) >>> rs2_data[4:0]) :
                                    (rs1_data >> rs2_data[4:0]);
                            end
                            3'b110: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data | rs2_data; end
                            3'b111: begin rf_we=1'b1; rf_waddr=rd; rf_wdata=rs1_data & rs2_data; end
                            default: ;
                        endcase
                    end
                end
                7'b0001011: begin // Custom CNN instruction
                    if (cnn_ready && (rd != 0)) begin
                        rf_we=1'b1; rf_waddr=rd; rf_wdata=cnn_rd_data;
                    end
                end
                default: ;
            endcase
        end else if ((state == ST_LOAD_WAIT) && dmem_valid && dmem_ready) begin
            if (load_rd != 0) begin
                rf_we=1'b1; rf_waddr=load_rd; rf_wdata=dmem_rdata;
            end
        end
    end

    // ========================================================
    // Distributed register-file write enables
    //
    // Each architectural register has a local write-enable decode.
    // This avoids one variable-indexed write mux feeding the entire
    // register array and gives synthesis a chance to place the enable
    // logic closer to each destination register.
    //
    // The write-data bus remains shared. This is a low-risk structural
    // timing experiment; post-route timing must be measured to confirm
    // whether it improves this particular FPGA implementation.
    // ========================================================

    // Capture the decoded write result here.  The architectural register file
    // consumes this registered result on the following edge, during ST_FETCH.
    always_ff @(posedge clk) begin
        if (!resetn) begin
            wb_valid <= 1'b0;
            wb_addr  <= 5'd0;
            wb_data  <= 32'd0;
        end else begin
            wb_valid <= rf_we;
            if (rf_we) begin
                wb_addr <= rf_waddr;
                wb_data <= rf_wdata;
            end
        end
    end

    // x0 is architecturally hardwired to zero.
    always_ff @(posedge clk) begin
        if (!resetn)
            regs[0] <= 32'd0;
        else
            regs[0] <= 32'd0;
    end

    genvar rf_index;
    generate
        for (rf_index = 1; rf_index < 32; rf_index = rf_index + 1) begin : gen_regfile_write
            always_ff @(posedge clk) begin
                if (!resetn) begin
                    regs[rf_index] <= 32'd0;
                end else if (wb_valid && (wb_addr == rf_index)) begin
                    regs[rf_index] <= wb_data;
                end
            end
        end
    endgenerate

    // ========================================================
    // Sequential CPU
    // ========================================================
    always_ff @(posedge clk) begin
        if (!resetn) begin
            pc <= 32'd0;
            instruction <= 32'd0;
            state <= ST_FETCH;
            load_rd <= 5'd0;
            dmem_addr_reg <= 32'd0;
            dmem_wdata_reg <= 32'd0;
            dmem_wstrb_reg <= 4'd0;
            branch_taken <= 1'b0;
            branch_target <= 32'd0;
        end else begin

            case (state)
                ST_FETCH: begin
                    if (imem_valid && imem_ready) begin
                        instruction <= imem_rdata;
                        state <= ST_EXECUTE;
                    end
                end

                ST_EXECUTE: begin
                    case (opcode)
                        // LUI
                        7'b0110111: begin

                            pc <= pc + 32'd4;
                            state <= ST_FETCH;
                        end

                        // AUIPC
                        7'b0010111: begin

                            pc <= pc + 32'd4;
                            state <= ST_FETCH;
                        end

                        // JAL
                        7'b1101111: begin

                            pc <= pc + imm_j;
                            state <= ST_FETCH;
                        end

                        // JALR
                        7'b1100111: begin
                            if (funct3 == 3'b000) begin

                                pc <= (rs1_data + imm_i) & 32'hFFFFFFFE;
                                state <= ST_FETCH;
                            end else begin
                                pc <= pc + 32'd4;
                                state <= ST_FETCH;
                            end
                        end

                        // BRANCH
                        7'b1100011: begin
                            case (funct3)
                                3'b000: branch_taken <= (rs1_data == rs2_data); // BEQ
                                3'b001: branch_taken <= (rs1_data != rs2_data); // BNE
                                3'b100: branch_taken <= ($signed(rs1_data) < $signed(rs2_data)); // BLT
                                3'b101: branch_taken <= ($signed(rs1_data) >= $signed(rs2_data)); // BGE
                                3'b110: branch_taken <= (rs1_data < rs2_data); // BLTU
                                3'b111: branch_taken <= (rs1_data >= rs2_data); // BGEU
                                default: branch_taken <= 1'b0;
                            endcase
                            branch_target <= pc + imm_b;
                            state <= ST_BRANCH;
                        end

                        // LOAD
                        7'b0000011: begin
                            if (funct3 == 3'b010) begin // LW
                                dmem_addr_reg <= rs1_data + imm_i;
                                dmem_wdata_reg <= 32'd0;
                                dmem_wstrb_reg <= 4'b0000;
                                load_rd <= rd;
                                state <= ST_LOAD_WAIT;
                            end else begin
                                pc <= pc + 32'd4;
                                state <= ST_FETCH;
                            end
                        end

                        // STORE
                        7'b0100011: begin
                            if (funct3 == 3'b010) begin // SW
                                dmem_addr_reg <= rs1_data + imm_s;
                                dmem_wdata_reg <= rs2_data;
                                dmem_wstrb_reg <= 4'b1111;
                                state <= ST_STORE_WAIT;
                            end else begin
                                pc <= pc + 32'd4;
                                state <= ST_FETCH;
                            end
                        end

                        // OP-IMM: register write handled by centralized write port
                        7'b0010011: begin
                            pc <= pc + 32'd4;
                            state <= ST_FETCH;
                        end

                        // REGISTER OPERATIONS: register write handled by centralized write port
                        7'b0110011: begin
                            pc <= pc + 32'd4;
                            state <= ST_FETCH;
                        end

                        // =========================================
                        // CUSTOM CNN INSTRUCTION
                        // =========================================
                       7'b0001011: begin
                            $display("[CPU] Custom instr: funct3=%d, rs1=%d, rs2=%d, rd=%d", funct3, rs1, rs2, rd);
                            if (cnn_ready) begin
                                pc <= pc + 32'd4;
                                state <= ST_FETCH;
                            end else begin
                                $display("[CPU] Custom instr waiting for cnn_ready");
                            end
                        end

                        // NOP / unknown instruction
                        default: begin
                            pc <= pc + 32'd4;
                            state <= ST_FETCH;
                        end
                    endcase
                end

                ST_LOAD_WAIT: begin
                    if (dmem_valid && dmem_ready) begin

                        pc <= pc + 32'd4;
                        state <= ST_FETCH;
                    end
                end

                ST_STORE_WAIT: begin
                    if (dmem_valid && dmem_ready) begin
                        pc <= pc + 32'd4;
                        state <= ST_FETCH;
                    end
                end

                ST_BRANCH: begin
                    pc <= branch_taken ? branch_target : pc_plus4;
                    state <= ST_FETCH;
                end

                default: state <= ST_FETCH;
            endcase
        end
    end
endmodule
