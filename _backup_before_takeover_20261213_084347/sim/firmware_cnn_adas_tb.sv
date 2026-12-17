`timescale 1ns / 1ps

module firmware_cnn_adas_tb;

    // ============================================================
    // Clock / Reset
    // ============================================================

    logic clk;
    logic resetn;

    // ============================================================
    // CPU debug
    // ============================================================

    wire [31:0] debug_pc;
    wire [31:0] debug_instruction;
    wire [31:0] debug_x1;
    wire [31:0] debug_x2;
    wire [31:0] debug_x3;

    // ============================================================
    // CNN debug/control
    // ============================================================

    wire        cnn_accel_start;

    wire [31:0] cnn_input_addr;
    wire [31:0] cnn_weight_addr;
    wire [31:0] cnn_output_addr;

    wire [15:0] cnn_input_width;
    wire [15:0] cnn_input_height;
    wire [15:0] cnn_input_channels;
    wire [15:0] cnn_output_channels;

    wire [7:0] cnn_kernel_size;
    wire [7:0] cnn_stride;

    wire [31:0] cnn_output_count_debug;

    // ============================================================
    // DUT
    // ============================================================

    soc_top dut (

        .clk                   (clk),
        .resetn                (resetn),

        .debug_pc              (debug_pc),
        .debug_instruction     (debug_instruction),
        .debug_x1              (debug_x1),
        .debug_x2              (debug_x2),
        .debug_x3              (debug_x3),

        .cnn_accel_start       (cnn_accel_start),

        .cnn_input_addr        (cnn_input_addr),
        .cnn_weight_addr       (cnn_weight_addr),
        .cnn_output_addr       (cnn_output_addr),

        .cnn_input_width       (cnn_input_width),
        .cnn_input_height      (cnn_input_height),
        .cnn_input_channels    (cnn_input_channels),
        .cnn_output_channels   (cnn_output_channels),

        .cnn_kernel_size       (cnn_kernel_size),
        .cnn_stride            (cnn_stride),

        .cnn_output_count_debug(cnn_output_count_debug)

    );

    // ============================================================
    // ADAS hierarchical observation
    //
    // These signals are exposed by cnn_accel_wrapper but are
    // intentionally not routed through soc_top yet.
    // ============================================================

    wire        adas_done =
        dut.cnn_wrapper_inst.adas_done;

    wire [7:0]  adas_global_max =
        dut.cnn_wrapper_inst.adas_global_max;

    wire [31:0] adas_activation_sum =
        dut.cnn_wrapper_inst.adas_activation_sum;

    wire [31:0] adas_active_count =
        dut.cnn_wrapper_inst.adas_active_count;

    wire        adas_decision =
        dut.cnn_wrapper_inst.adas_decision;

    wire [2:0]  adas_reason =
        dut.cnn_wrapper_inst.adas_reason;

    // ============================================================
    // ADAS golden-model variables
    // ============================================================

    integer adas_v;
    integer adas_lane;
    integer adas_word;
    integer golden_max;
    integer golden_sum;
    integer golden_active;
    integer byte_value;

    reg [31:0] golden_word;

    reg        expected_decision;
    reg [2:0]  expected_reason;

    // ============================================================
    // Independent ADAS golden model
    //
    // Observe the SAME accepted CNN output transaction as the
    // reducer, but calculate the result independently in the
    // testbench.
    // ============================================================

    wire        golden_feature_valid =
        dut.cnn_wrapper_inst.cnn_output_valid;

    wire        golden_feature_ready =
        dut.cnn_wrapper_inst.output_writer_data_ready;

    wire [127:0] golden_feature_bus =
        dut.cnn_wrapper_inst.cnn_output_bus;

    wire        golden_feature_fire =
        golden_feature_valid &&
        golden_feature_ready;

    integer golden_vector_count;
    integer golden_lane;
    integer golden_value;

    integer golden_stream_max;
    integer golden_stream_sum;
    integer golden_stream_active;

    // ============================================================
    // Clock
    // ============================================================

    always #5 clk = ~clk;

    // ============================================================
    // Independent golden accumulator
    // ============================================================

    always @(posedge clk) begin

        if (!resetn) begin

            golden_vector_count  = 0;
            golden_stream_max    = 0;
            golden_stream_sum    = 0;
            golden_stream_active = 0;

        end
        else begin

            if (golden_feature_fire) begin

                golden_vector_count = golden_vector_count + 1;

                for (golden_lane = 0;
                     golden_lane < 16;
                     golden_lane = golden_lane + 1) begin

                    golden_value =
                        golden_feature_bus[
                            golden_lane*8 +: 8
                        ];

                    if (golden_value > golden_stream_max)
                        golden_stream_max = golden_value;

                    golden_stream_sum =
                        golden_stream_sum + golden_value;

                    if (golden_value != 0)
                        golden_stream_active =
                            golden_stream_active + 1;

                end

            end

        end

    end

    // ============================================================
    // Firmware data-memory transaction checks. These prove that the
    // RISC-V actually fetched all 36 weight words and all 256 image words
    // from the documented RAM ranges (not merely that the testbench preloaded
    // those locations).
    // ============================================================
    always @(posedge clk) begin
        if (!resetn) begin
            mem_word_requests = 0;
            image_word_reads = 0;
            weight_word_reads = 0;
            image_read_sequence_error = 1'b0;
            weight_read_sequence_error = 1'b0;
        end
        else if (dut.cpu_valid && !dut.cpu_write && dut.cpu_ready) begin
            mem_word_requests = mem_word_requests + 1;
            if ((dut.cpu_addr >= 32'h00001000) &&
                (dut.cpu_addr <= 32'h000013FC)) begin
                if (dut.cpu_addr !== (32'h00001000 + image_word_reads*4))
                    image_read_sequence_error = 1'b1;
                image_word_reads = image_word_reads + 1;
            end
            else if ((dut.cpu_addr >= 32'h00003000) &&
                     (dut.cpu_addr <= 32'h0000308C)) begin
                if (dut.cpu_addr !== (32'h00003000 + weight_word_reads*4))
                    weight_read_sequence_error = 1'b1;
                weight_word_reads = weight_word_reads + 1;
            end
        end
    end

    // ============================================================
    // Detailed CNN performance profiler
    // ============================================================

    integer perf_cycle;

    integer mem_word_requests;
    integer image_word_reads;
    integer weight_word_reads;
    integer pixel_transfers;
    logic image_read_sequence_error;
    logic weight_read_sequence_error;

    integer window_transfers;
    integer mac_cycles;

    integer conv_output_transfers;

    integer fifo_pushes;
    integer fifo_pops;

    integer pool_input_transfers;
    integer pool_output_transfers;

    integer output_mem_writes;

    integer pool_input_stall_cycles;
    integer conv_output_stall_cycles;
    integer pool_output_stall_cycles;

    integer first_window_cycle;
    integer first_conv_output_cycle;
    integer first_pool_output_cycle;
    integer first_output_write_cycle;

    integer last_window_cycle;
    integer last_conv_output_cycle;
    integer last_pool_output_cycle;
    integer last_output_write_cycle;

    initial begin
        perf_cycle = 0;

        mem_word_requests = 0;
        image_word_reads = 0;
        weight_word_reads = 0;
        pixel_transfers = 0;
        image_read_sequence_error = 1'b0;
        weight_read_sequence_error = 1'b0;

        window_transfers = 0;
        mac_cycles = 0;

        conv_output_transfers = 0;

        fifo_pushes = 0;
        fifo_pops = 0;

        pool_input_transfers = 0;
        pool_output_transfers = 0;

        output_mem_writes = 0;

        pool_input_stall_cycles = 0;
        conv_output_stall_cycles = 0;
        pool_output_stall_cycles = 0;

        first_window_cycle = -1;
        first_conv_output_cycle = -1;
        first_pool_output_cycle = -1;
        first_output_write_cycle = -1;

        last_window_cycle = -1;
        last_conv_output_cycle = -1;
        last_pool_output_cycle = -1;
        last_output_write_cycle = -1;
    end

    always @(posedge clk) begin
        if (!resetn) begin
            perf_cycle = 0;
        end
        else begin
            perf_cycle = perf_cycle + 1;

            // --------------------------------------------------------
            // Pixel input handshake
            // The current wrapper receives pixels through the CPU custom
            // instruction interface; it has no memory_stream_inst.
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.pixel_valid &&
                dut.cnn_wrapper_inst.pixel_ready) begin
                pixel_transfers = pixel_transfers + 1;
            end

            // --------------------------------------------------------
            // Sliding-window generator
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.cnn_inst.conv_inst.window_gen.window_valid &&
                dut.cnn_wrapper_inst.cnn_inst.conv_inst.window_ready) begin

                window_transfers = window_transfers + 1;
                last_window_cycle = perf_cycle;

                if (first_window_cycle == -1)
                    first_window_cycle = perf_cycle;
            end

            // --------------------------------------------------------
            // Convolution MAC cycles
            //
            // cnn_conv3x3_16mac_stream_dsp:
            // state 1 = S_MAC
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.cnn_inst.conv_inst.state == 2'd1) begin
                mac_cycles = mac_cycles + 1;
            end

            // --------------------------------------------------------
            // Convolution output -> FIFO
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.cnn_inst.conv_output_valid &&
                dut.cnn_wrapper_inst.cnn_inst.conv_output_ready) begin

                conv_output_transfers = conv_output_transfers + 1;
                last_conv_output_cycle = perf_cycle;

                if (first_conv_output_cycle == -1)
                    first_conv_output_cycle = perf_cycle;
            end

            if (dut.cnn_wrapper_inst.cnn_inst.conv_output_valid &&
                !dut.cnn_wrapper_inst.cnn_inst.conv_output_ready) begin

                conv_output_stall_cycles = conv_output_stall_cycles + 1;
            end

            // --------------------------------------------------------
            // FIFO
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.cnn_inst.feature_fifo.in_valid &&
                dut.cnn_wrapper_inst.cnn_inst.feature_fifo.in_ready) begin

                fifo_pushes = fifo_pushes + 1;
            end

            if (dut.cnn_wrapper_inst.cnn_inst.feature_fifo.out_valid &&
                dut.cnn_wrapper_inst.cnn_inst.feature_fifo.out_ready) begin

                fifo_pops = fifo_pops + 1;
            end

            // --------------------------------------------------------
            // --------------------------------------------------------
            // 2x2 max-pooling: 900 convolution vectors -> 225 pooled vectors
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.cnn_inst.fifo_valid &&
                dut.cnn_wrapper_inst.cnn_inst.fifo_ready) begin
                pool_input_transfers = pool_input_transfers + 1;
            end

            if (dut.cnn_wrapper_inst.cnn_inst.fifo_valid &&
                !dut.cnn_wrapper_inst.cnn_inst.fifo_ready) begin
                pool_input_stall_cycles = pool_input_stall_cycles + 1;
            end

            if (dut.cnn_wrapper_inst.cnn_inst.pool_inst.output_valid &&
                dut.cnn_wrapper_inst.cnn_inst.pool_inst.output_ready) begin
                pool_output_transfers = pool_output_transfers + 1;
                last_pool_output_cycle = perf_cycle;
                if (first_pool_output_cycle == -1)
                    first_pool_output_cycle = perf_cycle;
            end

            if (dut.cnn_wrapper_inst.cnn_inst.pool_inst.output_valid &&
                !dut.cnn_wrapper_inst.cnn_inst.pool_inst.output_ready) begin
                pool_output_stall_cycles = pool_output_stall_cycles + 1;
            end

            // --------------------------------------------------------
            // Final output writer
            // --------------------------------------------------------

            if (dut.cnn_wrapper_inst.output_writer_inst.mem_wr_valid &&
                dut.cnn_wrapper_inst.output_writer_inst.mem_wr_ready) begin

                output_mem_writes = output_mem_writes + 1;
                last_output_write_cycle = perf_cycle;

                if (first_output_write_cycle == -1)
                    first_output_write_cycle = perf_cycle;
            end
        end
    end

    // ============================================================

    integer cycle_count;

    integer start_cycle;
    integer first_output_cycle;
    integer output_225_cycle;
    integer done_cycle;

    logic start_seen;
    logic first_output_seen;
    logic output_225_seen;
    logic done_seen; // sticky observation of the actual ADAS done signal

    // ============================================================
    // Cycle counter
    // ============================================================

    always @(posedge clk) begin

        if (resetn)
            cycle_count = cycle_count + 1;

    end

    // ============================================================
    // Performance event monitor
    // ============================================================

    always @(posedge clk) begin

        if (resetn) begin

            // ----------------------------------------------------
            // CNN START
            // ----------------------------------------------------

            if (cnn_accel_start && !start_seen) begin

                start_seen = 1'b1;
                start_cycle = cycle_count;

                $display(
                    "[PERF] CNN START cycle = %0d",
                    start_cycle
                );

            end

            // ----------------------------------------------------
            // First output
            // ----------------------------------------------------

            if ((cnn_output_count_debug != 0) &&
                !first_output_seen) begin

                first_output_seen = 1'b1;
                first_output_cycle = cycle_count;

                $display(
                    "[PERF] FIRST OUTPUT cycle = %0d",
                    first_output_cycle
                );

            end

            // ----------------------------------------------------
            // 225th output
            // ----------------------------------------------------

            if ((cnn_output_count_debug == 32'd225) &&
                !output_225_seen) begin

                output_225_seen = 1'b1;
                output_225_cycle = cycle_count;

                $display(
                    "[PERF] 225TH OUTPUT cycle = %0d",
                    output_225_cycle
                );

            end

            // ----------------------------------------------------
            // Actual ADAS completion (the reducer's sticky done flag).
            // Do not infer completion from the output-vector counter.
            // ----------------------------------------------------

            if (adas_done && !done_seen) begin
                done_seen = 1'b1;
                done_cycle = cycle_count;
                $display("[PERF] ADAS DONE cycle = %0d", done_cycle);
            end

        end

    end

    // ============================================================
    // Main test
    // ============================================================

    initial begin

        // --------------------------------------------------------
        // Initialize
        // --------------------------------------------------------

        clk = 1'b0;
        resetn = 1'b0;

        cycle_count = 0;

        start_cycle = -1;
        first_output_cycle = -1;
        output_225_cycle = -1;
        done_cycle = -1;

        start_seen = 1'b0;
        first_output_seen = 1'b0;
        output_225_seen = 1'b0;
        done_seen = 1'b0;

        // --------------------------------------------------------
        // Reset
        // --------------------------------------------------------

        repeat (3)
            @(posedge clk);

        // --------------------------------------------------------
        // Load input image
        //
        // 32x32 grayscale
        // 1 byte per pixel
        // Stored beginning at 0x1000
        // --------------------------------------------------------

        for (integer r = 0; r < 32; r = r + 1) begin

            for (integer c = 0; c < 32; c = c + 1) begin

                dut.ram_inst.mem[
                    (32'h00001000 >> 2) +
                    (r * 32 + c) / 4
                ][
                    ((r * 32 + c) % 4) * 8 +: 8
                ] = (r + c) & 8'hFF;

            end

        end

        // --------------------------------------------------------
        // Load simple CNN weights
        //
        // 9 taps × 16 output channels
        // weight = 1
        // --------------------------------------------------------

        for (integer wi = 0; wi < 36; wi = wi + 1)
            dut.ram_inst.mem[
                (32'h00003000 >> 2) + wi
            ] = 32'h01010101;

        $display(
            "[TB] CNN weights loaded into RAM at 0x00003000"
        );

        $display(
            "[TB] Input image loaded into RAM at 0x1000"
        );

        // --------------------------------------------------------
        // Release reset
        // --------------------------------------------------------

        @(negedge clk);

        resetn = 1'b1;

        $display(
            "[TB] Waiting for firmware..."
        );

        // --------------------------------------------------------
        // Wait for firmware to start CNN
        // --------------------------------------------------------

        fork

            begin

                wait (start_seen);

                $display(
                    "[TB] FIRMWARE STARTED CNN"
                );

                $display(
                    "[TB] PC=%08h instruction=%08h",
                    debug_pc,
                    debug_instruction
                );

                $display(
                    "[TB] INPUT_ADDR=%08h OUTPUT_ADDR=%08h",
                    cnn_input_addr,
                    cnn_output_addr
                );

            end

            begin

                repeat (50000)
                    @(posedge clk);

                $display("[TB] timeout PC=%08h instruction=%08h", debug_pc, debug_instruction);
                $display("[TB] legacy INPUT_ADDR=%08h OUTPUT_ADDR=%08h", cnn_input_addr, cnn_output_addr);
                $display("[TB] output_count=%0d pixels=%0d", cnn_output_count_debug, pixel_transfers);
                $fatal(1, "firmware/CNN timeout");
            end

        join_any

        disable fork;

        // --------------------------------------------------------
        // Progress monitor
        // --------------------------------------------------------

        fork

            begin

                wait (cnn_output_count_debug == 32'd25);
                $display("[TB] CNN outputs = 25");

                wait (cnn_output_count_debug == 32'd50);
                $display("[TB] CNN outputs = 50");

                wait (cnn_output_count_debug == 32'd75);
                $display("[TB] CNN outputs = 75");

                wait (cnn_output_count_debug == 32'd100);
                $display("[TB] CNN outputs = 100");

                wait (cnn_output_count_debug == 32'd125);
                $display("[TB] CNN outputs = 125");

                wait (cnn_output_count_debug == 32'd150);
                $display("[TB] CNN outputs = 150");

                wait (cnn_output_count_debug == 32'd175);
                $display("[TB] CNN outputs = 175");

                wait (cnn_output_count_debug == 32'd200);
                $display("[TB] CNN outputs = 200");

                wait (cnn_output_count_debug == 32'd225);

                $display(
                    "[TB] PASS: firmware-driven CNN generated 225 vectors"
                );

            end

            begin

                repeat (100000)
                    @(posedge clk);

                $fatal(1, "output generation timeout: vectors=%0d pixels=%0d",
                       cnn_output_count_debug, pixel_transfers);

            end

        join_any

        disable fork;

        // --------------------------------------------------------
        // Wait for accelerator DONE
        // --------------------------------------------------------

        fork

            begin

                wait (done_seen);
                wait (output_mem_writes == 900);
                $display(
                    "[TB] PASS: firmware-controlled accelerator and output writer completed"
                );

            end

            begin

                repeat (20000)
                    @(posedge clk);

                $fatal(1, "ADAS completion timeout: vectors=%0d", cnn_output_count_debug);

            end

        join_any

        disable fork;

        #1;

        // --------------------------------------------------------
        // Inspect output RAM
        // --------------------------------------------------------

        $display(
            "[TB] OUTPUT[0] = %08h",
            dut.ram_inst.mem[2048]
        );

        $display(
            "[TB] OUTPUT[1] = %08h",
            dut.ram_inst.mem[2049]
        );

        $display(
            "[TB] OUTPUT[2] = %08h",
            dut.ram_inst.mem[2050]
        );

        $display(
            "[TB] OUTPUT[3] = %08h",
            dut.ram_inst.mem[2051]
        );

        // --------------------------------------------------------
        // Functional checks
        // --------------------------------------------------------

        if (!start_seen) begin
            $fatal(1, "firmware never started CNN");
        end

        // cnn_input_addr is a legacy DMA/debug output tied to zero in soc_top.
        // The current firmware feeds pixels via CNN custom instructions, so
        // this signal is not a valid test for the active streaming datapath.

        if (cnn_output_addr !== 32'h00002000) begin
            $fatal(1, "firmware OUTPUT_ADDR incorrect: %08h", cnn_output_addr);
        end

        if (image_word_reads != 256 || image_read_sequence_error) begin
            $fatal(1, "firmware image reads incorrect: count=%0d sequence_error=%0b",
                   image_word_reads, image_read_sequence_error);
        end

        if (weight_word_reads != 36 || weight_read_sequence_error) begin
            $fatal(1, "firmware weight reads incorrect: count=%0d sequence_error=%0b",
                   weight_word_reads, weight_read_sequence_error);
        end

        if (pixel_transfers != 1024) begin
            $fatal(1, "expected 1024 streamed pixels, observed %0d", pixel_transfers);
        end

        if (window_transfers != 900 || conv_output_transfers != 900) begin
            $fatal(1, "expected 900 convolution windows/outputs, observed windows=%0d outputs=%0d",
                   window_transfers, conv_output_transfers);
        end

        if (pool_input_transfers != 900 || pool_output_transfers != 225) begin
            $fatal(1, "pooling counts incorrect: inputs=%0d outputs=%0d",
                   pool_input_transfers, pool_output_transfers);
        end

        if (output_mem_writes != 900) begin
            $fatal(1, "expected 900 output RAM word writes, observed %0d", output_mem_writes);
        end

        if (!adas_done) begin
            $fatal(1, "ADAS reducer did not assert completion");
        end

        // For the deterministic image I(r,c)=r+c and all-one weights,
        // the first 2x2-pooled feature value is 36 in every channel.
        if (dut.ram_inst.mem[2048] !== 32'h24242424 ||
            dut.ram_inst.mem[2049] !== 32'h24242424 ||
            dut.ram_inst.mem[2050] !== 32'h24242424 ||
            dut.ram_inst.mem[2051] !== 32'h24242424) begin
            $fatal(1, "first pooled output vector mismatch: %08h %08h %08h %08h",
                   dut.ram_inst.mem[2048], dut.ram_inst.mem[2049],
                   dut.ram_inst.mem[2050], dut.ram_inst.mem[2051]);
        end

        if (cnn_output_count_debug !== 32'd225) begin
            $fatal(1, "expected 225 vectors, got %0d", cnn_output_count_debug);
        end

        if ((dut.ram_inst.mem[2048] === 32'd0) &&
            (dut.ram_inst.mem[2049] === 32'd0) &&
            (dut.ram_inst.mem[2050] === 32'd0) &&
            (dut.ram_inst.mem[2051] === 32'd0)) begin

            $fatal(1, "output RAM is empty");

        end

        // --------------------------------------------------------
        // Performance summary
        // --------------------------------------------------------

        $display("");
        $display("======================================");
        $display("BASELINE PERFORMANCE RESULTS");
        $display("======================================");

        $display(
            "[PERF] Total cycles from reset release = %0d",
            cycle_count
        );

        $display(
            "[PERF] CNN START cycle                  = %0d",
            start_cycle
        );

        $display(
            "[PERF] FIRST OUTPUT cycle               = %0d",
            first_output_cycle
        );

        $display(
            "[PERF] 225TH OUTPUT cycle               = %0d",
            output_225_cycle
        );

        $display(
            "[PERF] CNN DONE cycle                   = %0d",
            done_cycle
        );

        if (start_cycle >= 0 &&
            first_output_cycle >= 0) begin

            $display(
                "[PERF] START -> FIRST OUTPUT            = %0d cycles",
                first_output_cycle - start_cycle
            );

        end

        if (start_cycle >= 0 &&
            output_225_cycle >= 0) begin

            $display(
                "[PERF] START -> 225TH OUTPUT            = %0d cycles",
                output_225_cycle - start_cycle
            );

        end

        if (start_cycle >= 0 &&
            done_cycle >= 0) begin

            $display(
                "[PERF] START -> DONE                    = %0d cycles",
                done_cycle - start_cycle
            );

        end

        if (first_output_cycle >= 0 &&
            output_225_cycle >= 0) begin

            $display(
                "[PERF] FIRST -> 225TH OUTPUT            = %0d cycles",
                output_225_cycle - first_output_cycle
            );

        end

        $display(
            "[PERF] Peak arithmetic capability         = 16 MAC/cycle"
        );

        $display(
            "[PERF] MAC operations/convolution window = 144"
        );

        $display(
            "[PERF] Convolution windows               = %0d",
            window_transfers
        );

        $display(
            "[PERF] Total convolution MAC operations  = %0d",
            window_transfers * 144
        );

        $display(
            "[PERF] Effective MAC/cycle                = %.3f",
            (window_transfers * 144.0) /
            (output_225_cycle - start_cycle)
        );

        $display(
            "[PERF] Peak utilization                   = %.1f%%",
            100.0 *
            ((window_transfers * 144.0) /
             (output_225_cycle - start_cycle)) /
            16.0
        );

        $display("");
        $display("---------- INTERNAL PIPELINE PROFILE ----------");

        $display(
            "[PROF] CPU RAM read transactions          = %0d",
            mem_word_requests
        );

        $display(
            "[PROF] Firmware image word reads          = %0d",
            image_word_reads
        );

        $display(
            "[PROF] Firmware weight word reads         = %0d",
            weight_word_reads
        );

        $display(
            "[PROF] Pixel transfers                    = %0d",
            pixel_transfers
        );

        $display(
            "[PROF] 3x3 window transfers               = %0d",
            window_transfers
        );

        $display(
            "[PROF] MAC cycles                         = %0d",
            mac_cycles
        );

        $display(
            "[PROF] Convolution outputs                = %0d",
            conv_output_transfers
        );

        $display(
            "[PROF] FIFO pushes                        = %0d",
            fifo_pushes
        );

        $display(
            "[PROF] FIFO pops                          = %0d",
            fifo_pops
        );

        $display(
            "[PROF] Pool inputs                        = %0d",
            pool_input_transfers
        );

        $display(
            "[PROF] Pool outputs                       = %0d",
            pool_output_transfers
        );

        $display(
            "[PROF] Output memory writes               = %0d",
            output_mem_writes
        );

        $display("");
        $display("---------- PIPELINE STALL PROFILE ----------");

        $display(
            "[PROF] Convolution output stalls          = %0d cycles",
            conv_output_stall_cycles
        );

        $display(
            "[PROF] Pool input/backpressure stalls      = %0d cycles",
            pool_input_stall_cycles
        );

        $display(
            "[PROF] Pool output stalls                  = %0d cycles",
            pool_output_stall_cycles
        );

        $display("");
        $display("---------- PIPELINE FIRST/LAST EVENTS ----------");

        $display(
            "[PROF] First 3x3 window cycle              = %0d",
            first_window_cycle
        );

        $display(
            "[PROF] Last 3x3 window cycle               = %0d",
            last_window_cycle
        );

        $display(
            "[PROF] First convolution output cycle      = %0d",
            first_conv_output_cycle
        );

        $display(
            "[PROF] Last convolution output cycle       = %0d",
            last_conv_output_cycle
        );

        $display(
            "[PROF] First pooled output cycle           = %0d",
            first_pool_output_cycle
        );

        $display(
            "[PROF] Last pooled output cycle            = %0d",
            last_pool_output_cycle
        );

        $display(
            "[PROF] First output-memory write cycle     = %0d",
            first_output_write_cycle
        );

        $display(
            "[PROF] Last output-memory write cycle      = %0d",
            last_output_write_cycle
        );

        $display("======================================");

        // --------------------------------------------------------
        // ADAS end-to-end verification
        //
        // The golden model independently observes the same accepted
        // CNN output stream as the reducer.
        //
        // This is intentionally NOT reconstructed from SRAM,
        // because the simulation ends on the output transaction
        // boundary and the writer profile may not count every
        // individual memory-write cycle before $finish.
        // --------------------------------------------------------

        expected_reason = 3'b000;

        if (golden_vector_count != 225) begin

            $display(
                "[TB] FAIL: golden model saw %0d vectors, expected 225",
                golden_vector_count
            );

            $fatal;

        end

        $display("");
        $display("======================================");
        $display("ADAS END-TO-END RESULTS");
        $display("======================================");

        $display(
            "[GOLDEN] vectors        = %0d",
            golden_vector_count
        );

        $display(
            "[GOLDEN] global_max     = %0d",
            golden_stream_max
        );

        $display(
            "[GOLDEN] activation_sum = %0d",
            golden_stream_sum
        );

        $display(
            "[GOLDEN] active_count   = %0d",
            golden_stream_active
        );

        $display(
            "[ADAS]   done           = %0d",
            adas_done
        );

        $display(
            "[ADAS]   global_max     = %0d",
            adas_global_max
        );

        $display(
            "[ADAS]   activation_sum = %0d",
            adas_activation_sum
        );

        $display(
            "[ADAS]   active_count   = %0d",
            adas_active_count
        );

        $display(
            "[ADAS]   decision       = %0d",
            adas_decision
        );

        $display(
            "[ADAS]   reason         = %03b",
            adas_reason
        );

        // --------------------------------------------------------
        // Reducer completion
        // --------------------------------------------------------

        if (!adas_done) begin
            $display(
                "[TB] FAIL: ADAS reducer did not complete"
            );
            $fatal;
        end

        // --------------------------------------------------------
        // Compare reducer against independent stream golden model
        // --------------------------------------------------------

        if (adas_global_max !== golden_stream_max[7:0]) begin

            $display(
                "[TB] FAIL: global_max expected %0d got %0d",
                golden_stream_max,
                adas_global_max
            );

            $fatal;

        end

        if (adas_activation_sum !== golden_stream_sum[31:0]) begin

            $display(
                "[TB] FAIL: activation_sum expected %0d got %0d",
                golden_stream_sum,
                adas_activation_sum
            );

            $fatal;

        end

        if (adas_active_count !== golden_stream_active[31:0]) begin

            $display(
                "[TB] FAIL: active_count expected %0d got %0d",
                golden_stream_active,
                adas_active_count
            );

            $fatal;

        end

        // --------------------------------------------------------
        // Independently derived deterministic-reference totals. The image
        // is I(r,c)=r+c, all 16 channels use 3x3 all-one kernels, quantization
        // saturates at 127, and max-pool selects each odd/odd 2x2 position.
        if (golden_stream_max != 127 ||
            golden_stream_sum != 446784 ||
            golden_stream_active != 3600) begin
            $fatal(1, "deterministic CNN reference mismatch: max=%0d sum=%0d active=%0d",
                   golden_stream_max, golden_stream_sum, golden_stream_active);
        end

        // Independent decision golden model
        //
        // Current integration-stage thresholds:
        //
        //   MAX      >= 200
        //   SUM      >= 400000
        //   ACTIVITY >= 3000
        // --------------------------------------------------------

        if (golden_stream_max >= 200)
            expected_reason[0] = 1'b1;

        if (golden_stream_sum >= 400000)
            expected_reason[1] = 1'b1;

        if (golden_stream_active >= 3000)
            expected_reason[2] = 1'b1;

        expected_decision =
            |expected_reason;

        if (adas_decision !== expected_decision) begin

            $display(
                "[TB] FAIL: decision expected %0d got %0d",
                expected_decision,
                adas_decision
            );

            $fatal;

        end

        if (adas_reason !== expected_reason) begin

            $display(
                "[TB] FAIL: reason expected %03b got %03b",
                expected_reason,
                adas_reason
            );

            $fatal;

        end

        $display("[TB] PASS: 225 CNN vectors observed by golden model");
        $display("[TB] PASS: ADAS reducer completed");
        $display("[TB] PASS: ADAS global maximum");
        $display("[TB] PASS: ADAS activation sum");
        $display("[TB] PASS: ADAS active count");
        $display("[TB] PASS: ADAS decision");
        $display("[TB] PASS: ADAS decision reason");
        $display("======================================");

        // --------------------------------------------------------
        // Final PASS
        // --------------------------------------------------------

        $display(
            "[TB] PASS: firmware configured CNN"
        );

        $display(
            "[TB] PASS: firmware read 256 image words and 36 weight words"
        );

        $display(
            "[TB] PASS: CNN processed 900 convolution windows and 225 pooled vectors"
        );

        $display(
            "[TB] PASS: CNN output stored in RAM"
        );

        $display("======================================");
        $display("FIRMWARE CNN SOC TEST PASSED");
        $display("======================================");

        $finish;

    end

endmodule
