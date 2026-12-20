`timescale 1ns/1ps

// CME ingest and sequence recovery share one clock and reset. The Active Book
// and snapshot/replay controller connect through the external streams below.
module hft_top #(
    parameter int MAX_PACKET_BYTES = 1472,
    parameter int DEDUP_INDEX_BITS  = 10,
    parameter int FIFO_DEPTH       = 512,
    parameter int CNT_W            = 32
) (
    input  logic             aclk,
    input  logic             aresetn,

    // CME UDP payloads, one byte per transfer.
    input  logic [7:0]       s_axis_a_tdata,
    input  logic             s_axis_a_tvalid,
    input  logic             s_axis_a_tlast,
    output logic             s_axis_a_tready,
    input  logic [7:0]       s_axis_b_tdata,
    input  logic             s_axis_b_tvalid,
    input  logic             s_axis_b_tlast,
    output logic             s_axis_b_tready,

    // Part 3: in-order updates for the Active Book.
    output logic [255:0]     m_axis_active_tdata,
    output logic             m_axis_active_tvalid,
    output logic             m_axis_active_tlast,
    input  logic             m_axis_active_tready,

    // Part 4: buffered updates and recovery handoff.
    output logic [255:0]     m_axis_fifo_tdata,
    output logic             m_axis_fifo_tvalid,
    output logic             m_axis_fifo_tlast,
    input  logic             m_axis_fifo_tready,
    output logic             enter_recovery,
    output logic [31:0]      gap_first_seq,
    output logic [31:0]      gap_last_seq,
    input  logic             recovery_done,
    input  logic [31:0]      resume_seq,

    input  logic [CNT_W-1:0] cfg_wait_window,
    input  logic             cfg_kill_on_suspect,
    output logic             book_valid,
    output logic             kill_quotes,

    output logic [CNT_W-1:0] stat_pkts_active,
    output logic [CNT_W-1:0] stat_drop_old,
    output logic [CNT_W-1:0] stat_gap_suspects,
    output logic [CNT_W-1:0] stat_reorder_resolved,
    output logic [CNT_W-1:0] stat_recoveries,
    output logic [CNT_W-1:0] stat_late_fill,
    output logic [CNT_W-1:0] stat_wait_cycles,
    output logic [CNT_W-1:0] stat_invalid_cycles,
    output logic [CNT_W-1:0] stat_fifo_full_cycles,
    output logic [CNT_W-1:0] stat_input_stall_cycles,
    output logic [2:0]       dbg_state
);
    logic [255:0] event_tdata;
    logic         event_tvalid, event_tlast, event_tready;

    cme_ingest #(
        .MAX_PACKET_BYTES (MAX_PACKET_BYTES),
        .DEDUP_INDEX_BITS (DEDUP_INDEX_BITS)
    ) u_ingest (
        .aclk                (aclk),
        .aresetn             (aresetn),
        .s_axis_a_tdata      (s_axis_a_tdata),
        .s_axis_a_tvalid     (s_axis_a_tvalid),
        .s_axis_a_tlast      (s_axis_a_tlast),
        .s_axis_a_tready     (s_axis_a_tready),
        .s_axis_b_tdata      (s_axis_b_tdata),
        .s_axis_b_tvalid     (s_axis_b_tvalid),
        .s_axis_b_tlast      (s_axis_b_tlast),
        .s_axis_b_tready     (s_axis_b_tready),
        .m_axis_event_tdata  (event_tdata),
        .m_axis_event_tvalid (event_tvalid),
        .m_axis_event_tlast  (event_tlast),
        .m_axis_event_tready (event_tready)
    );

    seq_recovery_ctrl #(
        .DATA_W     (256),
        .FIFO_DEPTH (FIFO_DEPTH),
        .CNT_W      (CNT_W)
    ) u_recovery (
        .aclk                    (aclk),
        .aresetn                 (aresetn),
        .s_axis_event_tdata      (event_tdata),
        .s_axis_event_tvalid     (event_tvalid),
        .s_axis_event_tlast      (event_tlast),
        .s_axis_event_tready     (event_tready),
        .m_axis_active_tdata     (m_axis_active_tdata),
        .m_axis_active_tvalid    (m_axis_active_tvalid),
        .m_axis_active_tlast     (m_axis_active_tlast),
        .m_axis_active_tready    (m_axis_active_tready),
        .m_axis_fifo_tdata       (m_axis_fifo_tdata),
        .m_axis_fifo_tvalid      (m_axis_fifo_tvalid),
        .m_axis_fifo_tlast       (m_axis_fifo_tlast),
        .m_axis_fifo_tready      (m_axis_fifo_tready),
        .cfg_wait_window         (cfg_wait_window),
        .cfg_kill_on_suspect     (cfg_kill_on_suspect),
        .book_valid              (book_valid),
        .enter_recovery          (enter_recovery),
        .kill_quotes             (kill_quotes),
        .gap_first_seq           (gap_first_seq),
        .gap_last_seq            (gap_last_seq),
        .recovery_done           (recovery_done),
        .resume_seq              (resume_seq),
        .stat_pkts_active        (stat_pkts_active),
        .stat_drop_old           (stat_drop_old),
        .stat_gap_suspects       (stat_gap_suspects),
        .stat_reorder_resolved   (stat_reorder_resolved),
        .stat_recoveries         (stat_recoveries),
        .stat_late_fill          (stat_late_fill),
        .stat_wait_cycles        (stat_wait_cycles),
        .stat_invalid_cycles     (stat_invalid_cycles),
        .stat_fifo_full_cycles   (stat_fifo_full_cycles),
        .stat_input_stall_cycles (stat_input_stall_cycles),
        .dbg_state               (dbg_state)
    );
endmodule
