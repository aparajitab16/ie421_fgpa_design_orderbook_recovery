`timescale 1ns/1ps

module tb_hft_system;
    localparam int PACKET_BYTES = 76;
    localparam int TOPN = 2;
    localparam int LEVEL_W = 120;
    localparam logic [63:0] PRICE = 64'd123450000000;
    localparam logic [63:0] ORDER_ID = 64'd1152921504606846977;

    logic clk = 0, rst_n = 0;
    always #5 clk = ~clk;

    logic [7:0] data_a, data_b;
    logic valid_a, last_a, ready_a, valid_b, last_b, ready_b;
    logic snapshot_request, snapshot_valid, snapshot_ready, snapshot_empty;
    logic snapshot_data_valid, snapshot_data_ready, snapshot_data_last;
    logic [31:0] snapshot_seq, gap_first, gap_last, resume_seq;
    logic [195:0] snapshot_data;
    logic book_valid, top_valid, switch_done, switch_error, recovery_done;
    logic top_view_recovery;
    logic [7:0] top_bid_n, top_ask_n;
    logic [TOPN*LEVEL_W-1:0] top_bids, top_asks;
    logic [6:0] order_count;
    logic [31:0] active_last_seq;
    logic active_seq_valid, flag_lvl_ovf, flag_lvl_err, flag_tbl_full;

    hft_system_top #(.FIFO_DEPTH(8), .LEVELS(8), .TOPN(TOPN), .AW(6), .BW(4)) dut (
        .aclk(clk), .aresetn(rst_n),
        .s_axis_a_tdata(data_a), .s_axis_a_tvalid(valid_a), .s_axis_a_tlast(last_a), .s_axis_a_tready(ready_a),
        .s_axis_b_tdata(data_b), .s_axis_b_tvalid(valid_b), .s_axis_b_tlast(last_b), .s_axis_b_tready(ready_b),
        .cfg_wait_window(32'd400), .cfg_kill_on_suspect(1'b0),
        .cfg_security_id(32'd501), .cfg_filter_en(1'b1), .top_view_recovery(top_view_recovery),
        .snapshot_request(snapshot_request), .gap_first_seq(gap_first), .gap_last_seq(gap_last),
        .snapshot_valid(snapshot_valid), .snapshot_ready(snapshot_ready), .snapshot_seq(snapshot_seq),
        .snapshot_empty(snapshot_empty), .snapshot_data(snapshot_data), .snapshot_data_valid(snapshot_data_valid),
        .snapshot_data_ready(snapshot_data_ready), .snapshot_data_last(snapshot_data_last),
        .book_valid(book_valid), .kill_quotes(), .switch_done(switch_done), .switch_error(switch_error),
        .recovery_done(recovery_done), .resume_seq(resume_seq), .dbg_state(), .busy(), .top_valid(top_valid),
        .top_bid_n(top_bid_n), .top_ask_n(top_ask_n), .top_bids(top_bids), .top_asks(top_asks), .bid_levels(), .ask_levels(),
        .order_count(order_count), .active_last_seq(active_last_seq), .active_seq_valid(active_seq_valid),
        .flag_lvl_ovf(flag_lvl_ovf), .flag_lvl_err(flag_lvl_err), .flag_tbl_full(flag_tbl_full)
    );

    logic [8:0] payload [0:3*PACKET_BYTES-1];
    string dataset, wave_path, scenario;
    int requests, switches, handbacks, ingress_count, active_count, replay_count, replay_beats;
    logic [31:0] active_packets [0:15], replay_packets [0:15];
    logic [31:0] resume_seen;

    always @(posedge clk) begin
        if (!rst_n) begin
            requests <= 0;
            switches <= 0;
            handbacks <= 0;
            ingress_count <= 0;
            active_count <= 0;
            replay_count <= 0;
            replay_beats <= 0;
            resume_seen <= '0;
        end else begin
            if (snapshot_request) requests <= requests + 1;
            if (switch_done) switches <= switches + 1;
            if (recovery_done) begin
                if (switches != handbacks + 1 || book_valid)
                    $fatal(1, "%s: handback must follow the switch and precede book validity", scenario);
                handbacks <= handbacks + 1;
                resume_seen <= resume_seq;
            end
            if (dut.ingest_valid && dut.ingest_ready && dut.ingest_last)
                ingress_count <= ingress_count + 1;
            if (dut.active_valid && dut.active_ready && dut.active_last) begin
                active_packets[active_count] <= dut.active_data[31:0];
                active_count <= active_count + 1;
            end
            if (dut.replay_valid && dut.replay_ready) begin
                replay_beats <= replay_beats + 1;
                if (dut.replay_last) begin
                    replay_packets[replay_count] <= dut.replay_data[31:0];
                    replay_count <= replay_count + 1;
                end
            end
        end
    end

    task automatic reset_system;
        @(negedge clk);
        rst_n = 0;
        {valid_a, last_a, data_a} = '0;
        {valid_b, last_b, data_b} = '0;
        snapshot_valid = 0;
        snapshot_empty = 0;
        snapshot_seq = '0;
        snapshot_data_valid = 0;
        snapshot_data_last = 0;
        snapshot_data = '0;
        top_view_recovery = 0;
        repeat (4) @(negedge clk);
        rst_n = 1;
    endtask

    // Later sequence numbers reuse the same CME payload with only the four
    // little-endian packet-sequence bytes replaced.
    task automatic send_udp(input int packet, input logic [31:0] sequence_num, input bit on_b = 1'b0,
                            input int byte_count = PACKET_BYTES);
        logic [8:0] word;
        @(negedge clk);
        for (int byte_index = 0; byte_index < byte_count; byte_index++) begin
            word = payload[packet*byte_count + byte_index];
            if (byte_index < 4) word[7:0] = sequence_num[8*byte_index +: 8];
            if (on_b) begin
                {last_b, data_b} = word;
                valid_b = 1;
                do @(posedge clk); while (!ready_b);
            end else begin
                {last_a, data_a} = word;
                valid_a = 1;
                do @(posedge clk); while (!ready_a);
            end
            @(negedge clk);
        end
        if (on_b) valid_b = 0;
        else      valid_a = 0;
    endtask

    task automatic expect_book(input logic [31:0] sequence_num, input logic [39:0] qty);
        wait (top_valid && active_seq_valid && active_last_seq == sequence_num);
        @(negedge clk);
        if (!book_valid || top_ask_n !== 8'd0 || flag_lvl_err || flag_lvl_ovf || flag_tbl_full)
            $fatal(1, "%s: unexpected book status at sequence %0d", scenario, sequence_num);
        if (qty == 0) begin
            if (order_count !== 7'd0 || top_bid_n !== 8'd0)
                $fatal(1, "%s: expected empty book at sequence %0d", scenario, sequence_num);
        end else if (order_count !== 7'd1 || top_bid_n !== 8'd1 ||
                     top_bids[0 +: LEVEL_W] !== {16'd1, qty, PRICE}) begin
            $fatal(1, "%s: wrong best bid at sequence %0d (expected qty %0d)", scenario, sequence_num, qty);
        end
    endtask

    task automatic expect_gap(input logic [31:0] missing_seq, input int count);
        wait (requests == count);
        @(negedge clk);
        if (gap_first !== missing_seq || gap_last !== missing_seq || book_valid || top_valid || !snapshot_ready)
            $fatal(1, "%s: expected gap %0d, invalid book and snapshot ready", scenario, missing_seq);
    endtask

    task automatic send_snapshot(input logic [31:0] sequence_num, input logic [31:0] qty);
        @(negedge clk);
        snapshot_seq = sequence_num;
        snapshot_empty = (qty == 0);
        snapshot_valid = 1;
        do @(posedge clk); while (!snapshot_ready);
        @(negedge clk);
        snapshot_valid = 0;
        if (qty != 0) begin
            snapshot_data = {1'b0, 3'd1, qty, PRICE, ORDER_ID, 32'd501};
            snapshot_data_valid = 1;
            snapshot_data_last = 1;
            do @(posedge clk); while (!snapshot_data_ready);
            @(negedge clk);
            snapshot_data_valid = 0;
            snapshot_data_last = 0;
        end
    endtask

    task automatic expect_handoff(input logic [31:0] next_seq, input int count);
        wait (handbacks == count);
        @(negedge clk);
        if (resume_seen !== next_seq || switches != count || switch_error)
            $fatal(1, "%s: wrong switch count or resume sequence (expected %0d)", scenario, next_seq);
    endtask

    task automatic expect_ordered;
        if (requests != 0 || switches != 0 || active_count != 3 || replay_count != 0 ||
            active_packets[0] !== 32'd100 || active_packets[1] !== 32'd101 || active_packets[2] !== 32'd102)
            $fatal(1, "%s: expected active sequence 100, 101, 102 without recovery", scenario);
    endtask

    task automatic load_payload(input string case_name, input int byte_count);
        int fd;
        logic [8:0] word;
        fd = $fopen({dataset, "/cases/", case_name, "/feed_a.mem"}, "r");
        if (!fd) $fatal(1, "Cannot open CME case %s under %s", case_name, dataset);
        for (int i = 0; i < byte_count; i++) begin
            if ($fscanf(fd, "%h", word) != 1) $fatal(1, "Missing fixture byte %0d", i);
            payload[i] = word;
        end
        $fclose(fd);
    endtask

    initial begin
        if (!$value$plusargs("DATASET=%s", dataset)) dataset = "CME_MDP3_Vivado_dataset";
        if ($value$plusargs("WAVES=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(1, tb_hft_system);
        end
        load_payload("001_basic_add_change_delete", 3*PACKET_BYTES);

        scenario = "normal";
        reset_system();
        send_udp(0, 100);
        expect_book(100, 10);
        send_udp(1, 101);
        expect_book(101, 6);
        send_udp(2, 102);
        expect_book(102, 0);
        expect_ordered();
        $display("PASS normal: seq 100/101/102; best-bid qty 10 -> 6 -> empty");

        scenario = "late_backup";
        reset_system();
        send_udp(0, 100);
        send_udp(2, 102);
        send_udp(1, 101, 1'b1);
        expect_book(101, 6);
        expect_book(102, 0);
        expect_ordered();
        $display("PASS late_backup: Feed B supplied 101; active output 100 -> 101 -> 102");

        scenario = "repeated_recovery";
        reset_system();
        send_udp(0, 100);
        send_udp(2, 102);
        expect_gap(101, 1);
        send_snapshot(101, 6);
        wait (dut.snapshot_loaded);
        @(negedge clk);
        top_view_recovery = 1;
        #1;
        if (!top_valid || book_valid || top_bid_n !== 8'd1 || top_bids[0 +: LEVEL_W] !== {16'd1, 40'd6, PRICE})
            $fatal(1, "snapshot book did not contain the restored order before replay");
        top_view_recovery = 0;
        expect_handoff(103, 1);
        expect_book(102, 0);
        if (replay_count != 1 || replay_packets[0] !== 32'd102) $fatal(1, "replay must apply 102");
        send_udp(0, 103);
        expect_book(103, 10);
        send_udp(1, 105);
        expect_gap(104, 2);
        send_snapshot(104, 10);
        expect_handoff(106, 2);
        expect_book(105, 6);
        if (replay_count != 2 || replay_packets[1] !== 32'd105) $fatal(1, "second recovery did not apply 105");
        $display("PASS repeated_recovery: gap 101 -> resume 103; gap 104 -> resume 106");

        scenario = "snapshot_boundary";
        reset_system();
        send_udp(0, 100);
        send_udp(2, 102);
        expect_gap(101, 1);
        send_udp(0, 103, 1'b1);
        wait (ingress_count == 3);
        send_snapshot(102, 0);
        expect_handoff(104, 1);
        expect_book(103, 10);
        if (replay_count != 1 || replay_packets[0] !== 32'd103)
            $fatal(1, "snapshot must discard 102 (S) and replay only 103 (S+1)");
        $display("PASS snapshot_boundary: empty snapshot at 102, replay 103 and resume 104");

        scenario = "insufficient_snapshot";
        reset_system();
        send_udp(0, 100);
        send_udp(2, 102);
        expect_gap(101, 1);
        send_snapshot(100, 10);
        wait (switch_error);
        repeat (10) @(negedge clk);
        if (book_valid || top_valid || switches != 0 || handbacks != 0)
            $fatal(1, "a post-snapshot gap must leave the book invalid");
        $display("PASS insufficient_snapshot: replay gap flagged, book stayed invalid");

        scenario = "multievent_replay";
        reset_system();
        send_udp(0, 100);
        load_payload("032_stall_multi_output", 156);
        send_udp(0, 102, 1'b0, 156);
        expect_gap(101, 1);
        send_snapshot(101, 0);
        expect_handoff(103, 1);
        wait (top_valid && active_last_seq == 32'd102);
        @(negedge clk);
        if (replay_beats != 3 || replay_count != 1 || replay_packets[0] !== 32'd102 ||
            order_count !== 7'd2 || top_bid_n !== 8'd1 || top_ask_n !== 8'd1 ||
            top_bids[0 +: LEVEL_W] !== {16'd1, 40'd10, PRICE} ||
            top_asks[0 +: LEVEL_W] !== {16'd1, 40'd10, 64'd123460000000})
            $fatal(1, "three FIFO beats must replay as one packet and update both sides of the book");
        $display("PASS multievent_replay: 3 events in packet 102; one bid, one ask, resume 103");

        $display("PASS hft_system: 6 full-system scenarios");
        $finish;
    end

    initial begin
        #500000;
        $fatal(1, "%s: timeout, state=%0d last=%0d requests=%0d switches=%0d handbacks=%0d", scenario,
               dut.dbg_state, active_last_seq, requests, switches, handbacks);
    end
endmodule
