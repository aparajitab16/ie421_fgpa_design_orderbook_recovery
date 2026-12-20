`timescale 1ns/1ps

module tb_cme_ingest #(
    parameter int MAX_FEED_WORDS = 800000,
    parameter int MAX_PACKETS = 10000,
    parameter int MAX_EXPECTED_WORDS = 15000,
    parameter int MAX_STALL_INTERVALS = 100,
    parameter int DRAIN_CYCLES = 8192
);
    logic aclk = 0;
    always #5 aclk = !aclk;

    logic aresetn = 0;
    logic [7:0] data_a, data_b;
    logic valid_a, valid_b, last_a, last_b, ready_a, ready_b;
    logic [255:0] out_data;
    logic out_valid, out_last, out_ready;

    cme_ingest dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_a_tdata(data_a), .s_axis_a_tvalid(valid_a),
        .s_axis_a_tlast(last_a), .s_axis_a_tready(ready_a),
        .s_axis_b_tdata(data_b), .s_axis_b_tvalid(valid_b),
        .s_axis_b_tlast(last_b), .s_axis_b_tready(ready_b),
        .m_axis_event_tdata(out_data), .m_axis_event_tvalid(out_valid),
        .m_axis_event_tlast(out_last), .m_axis_event_tready(out_ready)
    );

    logic [8:0] a_mem [0:MAX_FEED_WORDS-1];
    logic [8:0] b_mem [0:MAX_FEED_WORDS-1];
    // Each row packs {earliest_cycle, feed, word_offset, byte_count}.
    logic [99:0] schedule [0:MAX_PACKETS-1];
    logic [63:0] stalls [0:MAX_STALL_INTERVALS-1];
    logic [256:0] expected [0:MAX_EXPECTED_WORDS-1];

    string dataset, staging, case_name;
    int count_a, count_b, packet_count, expected_count, stall_count, parallel_feeds;
    int next_packet, pos_a, pos_b, left_a, left_b, cycle;
    int cases_passed, total_events, total_held_cycles;
    logic add_stalls, staged_inputs;

    task automatic load_dataset_case(input string case_dir);
        logic [2047:0] header;
        logic [7:0] feed;
        logic [256:0] word;
        int file_id, parsed;
        int unsigned start_cycle, offset, byte_count, packet_seq, accepted_fixture;
        int unsigned stall_length;

        count_a = 0;
        count_b = 0;
        packet_count = 0;
        stall_count = 0;
        expected_count = 0;
        parallel_feeds = (case_name == "022_simultaneous_duplicate");

        file_id = $fopen({case_dir, "/schedule.csv"}, "r");
        if (!file_id || !$fgets(header, file_id))
            $fatal(1, "%s: cannot read schedule.csv", case_dir);
        while (!$feof(file_id)) begin
            parsed = $fscanf(file_id, "%d,%c,%d,%d,%d,%d", start_cycle, feed,
                             offset, byte_count, packet_seq, accepted_fixture);
            if (parsed == 6) begin
                if (packet_count == MAX_PACKETS || byte_count == 0 ||
                    (feed != "A" && feed != "B"))
                    $fatal(1, "%s: invalid schedule.csv row %0d", case_name, packet_count + 2);
                if (feed == "A") begin
                    if (offset != count_a || byte_count > MAX_FEED_WORDS - count_a)
                        $fatal(1, "%s: invalid Feed A range in schedule.csv", case_name);
                    count_a += byte_count;
                end else begin
                    if (offset != count_b || byte_count > MAX_FEED_WORDS - count_b)
                        $fatal(1, "%s: invalid Feed B range in schedule.csv", case_name);
                    count_b += byte_count;
                end
                // The sequence and validity columns are metadata, not stimulus.
                schedule[packet_count] = {start_cycle, 3'b000, (feed == "B"), offset, byte_count};
                packet_count++;
            end else if (parsed > 0 || !$feof(file_id)) begin
                $fatal(1, "%s: malformed schedule.csv row %0d", case_name, packet_count + 2);
            end
        end
        $fclose(file_id);

        file_id = $fopen({case_dir, "/output_ready_stalls.csv"}, "r");
        if (!file_id || !$fgets(header, file_id))
            $fatal(1, "%s: cannot read output_ready_stalls.csv", case_dir);
        while (!$feof(file_id)) begin
            parsed = $fscanf(file_id, "%d,%d", start_cycle, stall_length);
            if (parsed == 2) begin
                if (stall_count == MAX_STALL_INTERVALS)
                    $fatal(1, "%s: too many output stall intervals", case_name);
                stalls[stall_count] = {start_cycle, stall_length};
                stall_count++;
            end else if (parsed > 0 || !$feof(file_id)) begin
                $fatal(1, "%s: malformed output_ready_stalls.csv row %0d", case_name, stall_count + 2);
            end
        end
        $fclose(file_id);

        file_id = $fopen({case_dir, "/expected.mem"}, "r");
        if (!file_id)
            $fatal(1, "%s: cannot open expected.mem", case_dir);
        while (!$feof(file_id)) begin
            parsed = $fscanf(file_id, "%h", word);
            if (parsed == 1) begin
                if (expected_count == MAX_EXPECTED_WORDS)
                    $fatal(1, "%s: too many expected records", case_name);
                expected[expected_count] = word;
                expected_count++;
            end else if (!$feof(file_id)) begin
                $fatal(1, "%s: malformed expected.mem word %0d", case_name, expected_count + 1);
            end
        end
        $fclose(file_id);
    endtask

    task automatic load_feed(input string path, input logic feed_b, input int word_count);
        logic [31:0] word;
        int file_id, parsed;

        file_id = $fopen(path, "r");
        if (!file_id)
            $fatal(1, "%s: cannot open input file %s", case_name, path);
        for (int index = 0; index < word_count; index++) begin
            parsed = $fscanf(file_id, "%h", word);
            if (parsed != 1 || $isunknown(word) || word > 32'h1ff)
                $fatal(1, "%s: missing or invalid input word %0d in %s", case_name, index, path);
            if (feed_b)
                b_mem[index] = word[8:0];
            else
                a_mem[index] = word[8:0];
        end
        parsed = $fscanf(file_id, "%h", word);
        if (parsed == 1 || !$feof(file_id))
            $fatal(1, "%s: extra input after %0d words in %s", case_name, word_count, path);
        $fclose(file_id);
    endtask

    // A serialized fixture waits even if the next packet is on the other
    // feed. The simultaneous A/B fixture allows both sources to run.
    task automatic start_due_packet;
        logic feed_b;
        if (next_packet < packet_count && schedule[next_packet][99:68] <= cycle) begin
            feed_b = schedule[next_packet][64];
            if ((parallel_feeds && (feed_b ? left_b == 0 : left_a == 0)) ||
                (!parallel_feeds && left_a == 0 && left_b == 0)) begin
                if (feed_b) begin
                    pos_b = schedule[next_packet][63:32];
                    left_b = schedule[next_packet][31:0];
                end else begin
                    pos_a = schedule[next_packet][63:32];
                    left_a = schedule[next_packet][31:0];
                end
                next_packet++;
            end
        end
    endtask

    task automatic run_case;
        string case_dir;
        int seen, quiet_cycles, stall_index, held_cycles, forced_stall_cycles;
        int step_limit;
        logic [256:0] held_word, actual_word;
        logic held_valid, first_stall_started, mid_stall_started, inside_packet;
        logic [31:0] rng;

        case_dir = {dataset, "/cases/", case_name};
        if (!staged_inputs)
            load_dataset_case(case_dir);

        if (count_a > MAX_FEED_WORDS || count_b > MAX_FEED_WORDS ||
            packet_count < 1 || packet_count > MAX_PACKETS ||
            expected_count > MAX_EXPECTED_WORDS || stall_count > MAX_STALL_INTERVALS)
            $fatal(1, "%s: case exceeds testbench memory limits", case_name);

        if (count_a > 0)
            load_feed({case_dir, "/feed_a.mem"}, 1'b0, count_a);
        if (count_b > 0)
            load_feed({case_dir, "/feed_b.mem"}, 1'b1, count_b);
        if (staged_inputs) begin
            if (expected_count > 0)
                $readmemh({case_dir, "/expected.mem"}, expected, 0, expected_count - 1);
            $readmemh({staging, "/", case_name, ".schedule"}, schedule, 0, packet_count - 1);
            if (stall_count > 0)
                $readmemh({staging, "/", case_name, ".stall"}, stalls, 0, stall_count - 1);
        end

        @(negedge aclk);
        aresetn = 0;
        {valid_a, last_a, data_a} = '0;
        {valid_b, last_b, data_b} = '0;
        out_ready = 0;
        repeat (3) @(negedge aclk);

        aresetn = 1;
        next_packet = 0;
        left_a = 0;
        left_b = 0;
        seen = 0;
        quiet_cycles = 0;
        stall_index = 0;
        held_cycles = 0;
        held_valid = 0;
        first_stall_started = 0;
        mid_stall_started = 0;
        inside_packet = 0;
        forced_stall_cycles = 0;
        rng = 32'hac5a1ff7;
        step_limit = schedule[packet_count-1][99:68] +
                     10 * (count_a + count_b) + 3 * DRAIN_CYCLES;
        if (stall_count > 0)
            step_limit += stalls[stall_count-1][63:32] + stalls[stall_count-1][31:0];

        for (cycle = 0; quiet_cycles < DRAIN_CYCLES; cycle++) begin
            if (cycle > step_limit)
                $fatal(1, "%s: timeout at cycle %0d with %0d/%0d outputs",
                       case_name, cycle, seen, expected_count);

            // Drive on falling edges and consume bytes only on a handshake.
            start_due_packet();
            if (parallel_feeds)
                start_due_packet();
            valid_a = (left_a > 0);
            valid_b = (left_b > 0);
            if (valid_a) {last_a, data_a} = a_mem[pos_a];
            if (valid_b) {last_b, data_b} = b_mem[pos_b];

            while (stall_index < stall_count &&
                   cycle >= stalls[stall_index][63:32] + stalls[stall_index][31:0])
                stall_index++;
            out_ready = !(stall_index < stall_count && cycle >= stalls[stall_index][63:32]);

            if (add_stalls) begin
                // The fixture's timed stalls can end before this RTL
                // produces a record. Stall both the first actual record and
                // the first continuation record, if the case has one.
                if (!first_stall_started && out_valid === 1'b1) begin
                    first_stall_started = 1;
                    forced_stall_cycles = 3;
                end else if (!mid_stall_started && inside_packet && out_valid === 1'b1) begin
                    mid_stall_started = 1;
                    forced_stall_cycles = 3;
                end
                rng ^= rng << 13;
                rng ^= rng >> 17;
                rng ^= rng << 5;
                if (forced_stall_cycles > 0) begin
                    out_ready = 0;
                    forced_stall_cycles--;
                end else if (rng[2:0] < 3) begin
                    out_ready = 0;
                end
            end

            @(posedge aclk);
            if (valid_a && ready_a) begin
                left_a--;
                pos_a++;
            end
            if (valid_b && ready_b) begin
                left_b--;
                pos_b++;
            end

            actual_word = {out_last, out_data};
            if (held_valid && (out_valid !== 1'b1 || actual_word !== held_word))
                $fatal(1, "%s: output changed while stalled at cycle %0d", case_name, cycle);
            if (out_valid !== 1'b0 && out_valid !== 1'b1)
                $fatal(1, "%s: output TVALID is unknown at cycle %0d", case_name, cycle);
            held_valid = out_valid && !out_ready;
            if (held_valid) begin
                held_word = actual_word;
                held_cycles++;
            end
            if (out_valid && out_ready) begin
                inside_packet = !out_last;
                if (seen >= expected_count)
                    $fatal(1, "%s: extra record %0d at cycle %0d: %h",
                           case_name, seen, cycle, actual_word);
                if (actual_word !== expected[seen])
                    $fatal(1, "%s: record %0d at cycle %0d: got %h, expected %h",
                           case_name, seen, cycle, actual_word, expected[seen]);
                seen++;
            end

            // Keep observing the output after the final input handshake.
            // This catches delayed extra records in reject and dedup cases.
            if (next_packet == packet_count && left_a == 0 && left_b == 0 && !out_valid)
                quiet_cycles++;
            else
                quiet_cycles = 0;
            @(negedge aclk);
        end

        if (seen != expected_count)
            $fatal(1, "%s: got %0d records, expected %0d", case_name, seen, expected_count);
        if (add_stalls && expected_count > 0 && held_cycles < 3)
            $fatal(1, "%s: directed backpressure did not reach the DUT", case_name);

        cases_passed++;
        total_events += seen;
        total_held_cycles += held_cycles;
        $display("PASS %s (%0d records, %0d stalled valid cycles)", case_name, seen, held_cycles);
    endtask

    initial begin
        string wave_path;
        int input_file, parsed;
        if (!$value$plusargs("DATASET=%s", dataset))
            $fatal(1, "Set +DATASET to the directory containing cases/");
        staged_inputs = $value$plusargs("STAGING=%s", staging);
        if ($value$plusargs("CASE=%s", case_name))
            staged_inputs = 0;
        else if (!staged_inputs)
            case_name = "001_basic_add_change_delete";
        add_stalls = $test$plusargs("EXTRA_STALLS");
        if ($value$plusargs("WAVES=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0, dut);
        end

        cases_passed = 0;
        total_events = 0;
        total_held_cycles = 0;
        if (staged_inputs) begin
            input_file = $fopen({staging, "/cases.lst"}, "r");
            if (!input_file)
                $fatal(1, "Cannot open case list: %s/cases.lst", staging);
            while (!$feof(input_file)) begin
                parsed = $fscanf(input_file, "%s %d %d %d %d %d %d",
                                 case_name, count_a, count_b, packet_count,
                                 expected_count, stall_count, parallel_feeds);
                if (parsed == 7)
                    run_case();
                else if (parsed > 0 || !$feof(input_file))
                    $fatal(1, "Malformed case list near %s", case_name);
            end
            $fclose(input_file);
            if (cases_passed == 0)
                $fatal(1, "Case list is empty");
        end else begin
            run_case();
        end
        $display("PASS %0d cases, %0d output records, %0d checked stall cycles",
                 cases_passed, total_events, total_held_cycles);
        $finish;
    end
endmodule
