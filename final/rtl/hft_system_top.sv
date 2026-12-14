`timescale 1ns/1ps

module hft_system_top #(
    parameter int MAX_PACKET_BYTES = 1472,
    parameter int DEDUP_INDEX_BITS  = 10,
    parameter int FIFO_DEPTH       = 512,
    parameter int LEVELS           = 32,
    parameter int TOPN             = 5,
    parameter int AW               = 12,
    parameter int BW               = 10,
    parameter int PW               = 64,
    parameter int QW               = 40,
    parameter int CW               = 16
) (
    input  logic                       aclk,
    input  logic                       aresetn,

    input  logic [7:0]                 s_axis_a_tdata,
    input  logic                       s_axis_a_tvalid,
    input  logic                       s_axis_a_tlast,
    output logic                       s_axis_a_tready,
    input  logic [7:0]                 s_axis_b_tdata,
    input  logic                       s_axis_b_tvalid,
    input  logic                       s_axis_b_tlast,
    output logic                       s_axis_b_tready,

    input  logic [31:0]                cfg_wait_window,
    input  logic                       cfg_kill_on_suspect,
    input  logic [31:0]                cfg_security_id,
    input  logic                       cfg_filter_en,
    input  logic                       top_view_recovery,

    // An external snapshot source responds to snapshot_request with a header
    // and one 196-bit record per live order at snapshot_seq.
    output logic                       snapshot_request,
    output logic [31:0]                gap_first_seq,
    output logic [31:0]                gap_last_seq,
    input  logic                       snapshot_valid,
    output logic                       snapshot_ready,
    input  logic [31:0]                snapshot_seq,
    input  logic                       snapshot_empty,
    input  logic [195:0]               snapshot_data,
    input  logic                       snapshot_data_valid,
    output logic                       snapshot_data_ready,
    input  logic                       snapshot_data_last,

    output logic                       book_valid,
    output logic                       kill_quotes,
    output logic                       switch_done,
    output logic                       switch_error,
    output logic                       recovery_done,
    output logic [31:0]                resume_seq,
    output logic [2:0]                 dbg_state,
    output logic                       busy,
    output logic                       top_valid,
    output logic [7:0]                 top_bid_n,
    output logic [7:0]                 top_ask_n,
    output logic [TOPN*(PW+QW+CW)-1:0] top_bids,
    output logic [TOPN*(PW+QW+CW)-1:0] top_asks,
    output logic [15:0]                bid_levels,
    output logic [15:0]                ask_levels,
    output logic [AW:0]                order_count,
    output logic [31:0]                active_last_seq,
    output logic                       active_seq_valid,
    output logic                       flag_lvl_ovf,
    output logic                       flag_lvl_err,
    output logic                       flag_tbl_full
);
    logic [255:0] ingest_data, active_data, fifo_data, replay_data;
    logic ingest_valid, ingest_ready, ingest_last, sequence_ready;
    logic active_valid, active_ready, active_last;
    logic fifo_valid, fifo_ready, fifo_last, replay_fifo_ready;
    logic replay_valid, replay_ready, replay_last;
    logic loader_start, loader_valid, loader_ready, loader_last, loader_done;
    logic [31:0] loader_seq;
    logic [195:0] loader_data;
    logic header_pending, header_ready, header_allowed;
    logic rec_ctl_valid, rec_ctl_ready, rec_ctl_op;
    logic [31:0] rec_ctl_seq;
    logic rec_snap_valid, rec_snap_ready, rec_snap_side;
    logic [63:0] rec_snap_oid;
    logic [PW-1:0] rec_snap_price;
    logic [31:0] rec_snap_qty, rec_snap_instr;
    logic snapshot_loaded, replay_pause, sequence_error, caught_up;
    logic switch_req, switch_reject;
    logic [31:0] last_applied_seq;

    logic replay_window, ingress_mid_packet, switch_pending, switch_eligible, hold_ingress;
    logic [31:0] replay_target_seq;
    logic replay_target_valid;

    assign header_allowed = header_pending || snapshot_request;
    assign snapshot_ready = header_allowed && header_ready;
    always_ff @(posedge aclk) begin
        if (!aresetn)                                header_pending <= 1'b0;
        else if (snapshot_valid && snapshot_ready)  header_pending <= 1'b0;
        else if (snapshot_request)                  header_pending <= 1'b1;
    end

    // Part 2 is used unchanged. During recovery its FIFO TVALID exposes all
    // pending beats. Track completed FIFO packets and require an empty FIFO
    // at an ingress packet boundary before starting the atomic switch. Stop
    // admitting a new packet on that same cycle and hold it until handback.
    assign switch_eligible = replay_window && caught_up && !ingress_mid_packet;
    assign hold_ingress = switch_eligible || switch_pending;
    assign ingest_ready = sequence_ready && !hold_ingress;
    assign fifo_ready = replay_window && replay_fifo_ready;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            ingress_mid_packet <= 1'b0;
            switch_pending <= 1'b0;
            replay_window <= 1'b0;
            replay_target_valid <= 1'b0;
            replay_target_seq <= '0;
        end else begin
            if (ingest_valid && ingest_ready) ingress_mid_packet <= !ingest_last;
            if (switch_eligible) switch_pending <= 1'b1;
            if (recovery_done) switch_pending <= 1'b0;

            // Isolate each episode from the replayer's previous snapshot state.
            if (snapshot_request || recovery_done) begin
                replay_window <= 1'b0;
                replay_target_valid <= 1'b0;
            end else if (snapshot_loaded) begin
                replay_window <= 1'b1;
            end else if (fifo_valid && fifo_ready && fifo_last &&
                         (!replay_target_valid || fifo_data[31:0] > replay_target_seq)) begin
                replay_target_seq <= fifo_data[31:0];
                replay_target_valid <= 1'b1;
            end
        end
    end

    cme_ingest #(.MAX_PACKET_BYTES(MAX_PACKET_BYTES), .DEDUP_INDEX_BITS(DEDUP_INDEX_BITS)) u_ingest (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_a_tdata(s_axis_a_tdata), .s_axis_a_tvalid(s_axis_a_tvalid),
        .s_axis_a_tlast(s_axis_a_tlast), .s_axis_a_tready(s_axis_a_tready),
        .s_axis_b_tdata(s_axis_b_tdata), .s_axis_b_tvalid(s_axis_b_tvalid),
        .s_axis_b_tlast(s_axis_b_tlast), .s_axis_b_tready(s_axis_b_tready),
        .m_axis_event_tdata(ingest_data), .m_axis_event_tvalid(ingest_valid),
        .m_axis_event_tlast(ingest_last), .m_axis_event_tready(ingest_ready)
    );

    seq_recovery_ctrl #(.DATA_W(256), .FIFO_DEPTH(FIFO_DEPTH)) u_sequence (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_event_tdata(ingest_data), .s_axis_event_tvalid(ingest_valid && !hold_ingress),
        .s_axis_event_tlast(ingest_last), .s_axis_event_tready(sequence_ready),
        .m_axis_active_tdata(active_data), .m_axis_active_tvalid(active_valid),
        .m_axis_active_tlast(active_last), .m_axis_active_tready(active_ready),
        .m_axis_fifo_tdata(fifo_data), .m_axis_fifo_tvalid(fifo_valid),
        .m_axis_fifo_tlast(fifo_last), .m_axis_fifo_tready(fifo_ready),
        .cfg_wait_window(cfg_wait_window), .cfg_kill_on_suspect(cfg_kill_on_suspect),
        .book_valid(book_valid), .enter_recovery(snapshot_request), .kill_quotes(kill_quotes),
        .gap_first_seq(gap_first_seq), .gap_last_seq(gap_last_seq),
        .recovery_done(recovery_done), .resume_seq(resume_seq),
        .stat_pkts_active(), .stat_drop_old(), .stat_gap_suspects(),
        .stat_reorder_resolved(), .stat_recoveries(), .stat_late_fill(),
        .stat_wait_cycles(), .stat_invalid_cycles(), .stat_fifo_full_cycles(),
        .stat_input_stall_cycles(), .dbg_state(dbg_state)
    );

    order_book_engine #(.LEVELS(LEVELS), .TOPN(TOPN), .AW(AW), .BW(BW), .PW(PW), .QW(QW), .CW(CW)) u_book (
        .aclk(aclk), .aresetn(aresetn), .cfg_security_id(cfg_security_id), .cfg_filter_en(cfg_filter_en),
        .s_axis_active_tdata(active_data), .s_axis_active_tvalid(active_valid),
        .s_axis_active_tlast(active_last), .s_axis_active_tready(active_ready),
        .rec_ctl_valid(rec_ctl_valid), .rec_ctl_ready(rec_ctl_ready), .rec_ctl_op(rec_ctl_op), .rec_ctl_seq(rec_ctl_seq),
        .rec_snap_valid(rec_snap_valid), .rec_snap_ready(rec_snap_ready), .rec_snap_oid(rec_snap_oid),
        .rec_snap_side(rec_snap_side), .rec_snap_price(rec_snap_price), .rec_snap_qty(rec_snap_qty),
        .rec_snap_instr(rec_snap_instr), .s_axis_replay_tdata(replay_data), .s_axis_replay_tvalid(replay_valid),
        .s_axis_replay_tlast(replay_last), .s_axis_replay_tready(replay_ready),
        .switch_req(switch_req), .switch_done(switch_done), .switch_reject(switch_reject),
        .book_valid_in(book_valid), .top_view_recovery(top_view_recovery),
        .busy(busy), .active_book_id(), .active_last_seq(active_last_seq), .active_seq_valid(active_seq_valid),
        .recovery_last_seq(), .recovery_seq_valid(), .top_valid(top_valid),
        .top_bid_n(top_bid_n), .top_ask_n(top_ask_n), .top_bids(top_bids), .top_asks(top_asks),
        .bid_levels(bid_levels), .ask_levels(ask_levels), .order_count(order_count),
        .flag_lvl_ovf(flag_lvl_ovf), .flag_lvl_err(flag_lvl_err), .flag_tbl_full(flag_tbl_full),
        .cnt_unknown(), .cnt_dup_add(), .cnt_stale()
    );

    p4_snapshot_loader u_snapshot_loader (
        .aclk(aclk), .aresetn(aresetn),
        .snapshot_valid(snapshot_valid && header_allowed), .snapshot_ready(header_ready),
        .snapshot_seq(snapshot_seq), .snapshot_empty(snapshot_empty), .snapshot_data(snapshot_data),
        .snapshot_data_valid(snapshot_data_valid), .snapshot_data_ready(snapshot_data_ready),
        .snapshot_data_last(snapshot_data_last), .book_load_start(loader_start), .book_load_seq(loader_seq),
        .book_load_data(loader_data), .book_load_valid(loader_valid), .book_load_ready(loader_ready),
        .book_load_last(loader_last), .snapshot_loaded(loader_done)
    );

    p4_snapshot_book_adapter #(.PW(PW)) u_snapshot_adapter (
        .aclk(aclk), .aresetn(aresetn), .snapshot_start(loader_start), .snapshot_seq(loader_seq),
        .snapshot_record(loader_data), .snapshot_record_valid(loader_valid),
        .snapshot_record_ready(loader_ready), .snapshot_record_last(loader_last), .snapshot_stream_done(loader_done),
        .rec_ctl_valid(rec_ctl_valid), .rec_ctl_ready(rec_ctl_ready), .rec_ctl_op(rec_ctl_op), .rec_ctl_seq(rec_ctl_seq),
        .rec_snap_valid(rec_snap_valid), .rec_snap_ready(rec_snap_ready), .rec_snap_side(rec_snap_side),
        .rec_snap_oid(rec_snap_oid), .rec_snap_price(rec_snap_price), .rec_snap_qty(rec_snap_qty),
        .rec_snap_instr(rec_snap_instr), .snapshot_loaded(snapshot_loaded)
    );

    p4_replayer u_replayer (
        .aclk(aclk), .aresetn(aresetn),
        .snapshot_loaded(snapshot_loaded), .snapshot_seq(loader_seq), .replay_pause(replay_pause),
        .recovery_target_seq(replay_target_seq), .recovery_target_valid(replay_target_valid),
        .fifo_data(fifo_data), .fifo_valid(fifo_valid && replay_window), .fifo_last(fifo_last),
        .fifo_ready(replay_fifo_ready), .book_event_data(replay_data), .book_event_valid(replay_valid),
        .book_event_last(replay_last), .book_event_ready(replay_ready), .replay_active(),
        .last_applied_seq(last_applied_seq), .sequence_error(sequence_error), .caught_up(caught_up)
    );

    p4_switcher u_switcher (
        .aclk(aclk), .aresetn(aresetn), .enter_recovery(snapshot_request), .snapshot_loaded(snapshot_loaded),
        .caught_up(switch_eligible), .sequence_error(sequence_error), .last_applied_seq(last_applied_seq),
        .switch_done(switch_done), .switch_reject(switch_reject), .switch_req(switch_req),
        .recovery_done(recovery_done), .resume_seq(resume_seq), .replay_pause(replay_pause), .switch_error(switch_error)
    );
endmodule
