`timescale 1ns/1ps

// Part 1 + 2 demo using packets 100, 101 and 102 from the basic dataset case.
// Select +CASE=normal, +CASE=late (default), or +CASE=missing.
module tb_hft_top;
    localparam int PACKET_BYTES = 76;
    localparam int WAIT_WINDOW = 400;

    logic aclk = 0;
    always #5 aclk = !aclk;
    logic aresetn = 0;

    logic [7:0] data_a = 0, data_b = 0;
    logic valid_a = 0, last_a = 0, ready_a;
    logic valid_b = 0, last_b = 0, ready_b;
    logic [255:0] active_data, fifo_data;
    logic active_valid, active_last, fifo_valid, fifo_last;
    logic book_valid, enter_recovery;
    logic [31:0] gap_first_seq, gap_last_seq;
    logic [2:0] dbg_state;

    hft_top dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_a_tdata(data_a), .s_axis_a_tvalid(valid_a),
        .s_axis_a_tlast(last_a), .s_axis_a_tready(ready_a),
        .s_axis_b_tdata(data_b), .s_axis_b_tvalid(valid_b),
        .s_axis_b_tlast(last_b), .s_axis_b_tready(ready_b),
        .m_axis_active_tdata(active_data), .m_axis_active_tvalid(active_valid),
        .m_axis_active_tlast(active_last), .m_axis_active_tready(1'b1),
        .m_axis_fifo_tdata(fifo_data), .m_axis_fifo_tvalid(fifo_valid),
        .m_axis_fifo_tlast(fifo_last), .m_axis_fifo_tready(1'b0),
        .cfg_wait_window(WAIT_WINDOW), .cfg_kill_on_suspect(1'b0),
        .book_valid(book_valid), .enter_recovery(enter_recovery),
        .gap_first_seq(gap_first_seq), .gap_last_seq(gap_last_seq),
        .recovery_done(1'b0), .resume_seq(32'd0), .dbg_state(dbg_state)
    );

    // These signals can be added directly to the waveform as unsigned decimal.
    wire [31:0] part1_seq = dut.event_tdata[31:0];
    wire [31:0] part2_seq = active_data[31:0];
    wire [31:0] fifo_head_seq = fifo_data[31:0];
    wire part1_transfer = dut.event_tvalid && dut.event_tready;
    wire part2_transfer = active_valid;

    logic [8:0] payload [0:3*PACKET_BYTES-1];
    logic [256:0] expected [0:2];
    string dataset, scenario, case_dir, wave_path;
    int part1_count = 0, part2_count = 0, recovery_count = 0;
    int packet_order [0:2];
    logic last_book_valid;
    logic [2:0] last_state;

    // Present bytes before the rising edge and hold each until accepted.
    task automatic send_packet(input int packet, input bit feed_b);
        for (int i = 0; i < PACKET_BYTES; i++) begin
            if (feed_b) begin
                {last_b, data_b} = payload[packet*PACKET_BYTES+i];
                valid_b = 1;
                do @(posedge aclk); while (!ready_b);
            end else begin
                {last_a, data_a} = payload[packet*PACKET_BYTES+i];
                valid_a = 1;
                do @(posedge aclk); while (!ready_a);
            end
            @(negedge aclk);
        end
        valid_a = 0;
        valid_b = 0;
    endtask

    always @(posedge aclk) begin
        if (aresetn) begin
            if (part1_transfer) begin
                if (part1_count >= 3 || {dut.event_tlast, dut.event_tdata} !== expected[packet_order[part1_count]])
                    $fatal(1, "Part 1 output mismatch at transfer %0d", part1_count);
                $display("TRACE %0d part1 %0d", $time, part1_seq);
                part1_count++;
            end
            if (part2_transfer) begin
                if (part2_count >= 3 || {active_last, active_data} !== expected[part2_count])
                    $fatal(1, "Part 2 active output mismatch at transfer %0d", part2_count);
                $display("TRACE %0d part2 %0d", $time, part2_seq);
                part2_count++;
            end
            if (enter_recovery) begin
                if (scenario != "missing" || book_valid !== 1'b0 ||
                    gap_first_seq !== 32'd101 || gap_last_seq !== 32'd101 ||
                    fifo_valid !== 1'b1 || {fifo_last, fifo_data} !== expected[2])
                    $fatal(1, "Unexpected recovery state or FIFO head");
                $display("TRACE %0d gap %0d %0d", $time, gap_first_seq, gap_last_seq);
                recovery_count++;
            end
        end
    end

    always @(negedge aclk) begin
        if (aresetn && (book_valid !== last_book_valid || dbg_state !== last_state)) begin
            $display("TRACE %0d state %0d %0d", $time, dbg_state, book_valid);
        end
        last_book_valid = book_valid;
        last_state = dbg_state;
    end
    initial begin
        int feed_file, expected_file;
        logic [8:0] input_word;
        logic [256:0] expected_word;
        if (!$value$plusargs("DATASET=%s", dataset)) dataset = "CME_MDP3_Vivado_dataset";
        if (!$value$plusargs("CASE=%s", scenario)) scenario = "late";
        if (scenario != "normal" && scenario != "late" && scenario != "missing")
            $fatal(1, "Set CASE to normal, late, or missing");
        if ($value$plusargs("WAVES=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(1, tb_hft_top);
        end
        case_dir = {dataset, "/cases/001_basic_add_change_delete"};
        // Open via SystemVerilog file I/O to report a bad DATASET path explicitly.
        feed_file = $fopen({case_dir, "/feed_a.mem"}, "r");
        expected_file = $fopen({case_dir, "/expected.mem"}, "r");
        if (!feed_file || !expected_file) $fatal(1, "Cannot open vectors in %s", case_dir);
        for (int i = 0; i < 3*PACKET_BYTES; i++) begin
            if ($fscanf(feed_file, "%h", input_word) != 1) $fatal(1, "Missing feed word %0d", i);
            payload[i] = input_word;
        end
        for (int i = 0; i < 3; i++) begin
            if ($fscanf(expected_file, "%h", expected_word) != 1) $fatal(1, "Missing expected word %0d", i);
            expected[i] = expected_word;
        end
        $fclose(feed_file);
        $fclose(expected_file);

        packet_order[0] = 0;
        packet_order[1] = (scenario == "normal") ? 1 : 2;
        packet_order[2] = (scenario == "normal") ? 2 : 1;
        repeat (4) @(negedge aclk);
        aresetn = 1;
        for (int i = 0; i < ((scenario == "missing") ? 2 : 3); i++)
            send_packet(packet_order[i], scenario == "late" && i == 2);
        repeat (2*WAIT_WINDOW) @(negedge aclk);

        if (scenario == "missing") begin
            if (part1_count != 2 || part2_count != 1 || recovery_count != 1 || book_valid !== 1'b0)
                $fatal(1, "Expected a single gap for packet 101");
        end else if (part1_count != 3 || part2_count != 3 || recovery_count != 0 || book_valid !== 1'b1) begin
            $fatal(1, "Expected three ordered outputs and no recovery request");
        end
        $display("PASS %s: Part 1=%0d, Part 2=%0d, recovery=%0d", scenario, part1_count, part2_count, recovery_count);
        $finish;
    end

    initial begin
        #20000;
        $fatal(1, "Simulation timed out");
    end
endmodule
