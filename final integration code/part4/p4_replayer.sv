// Part 4: replay Part 2's FIFO into the Recovery Book after snapshot load.
//
// Event format follows cme_ingest/seq_recovery_ctrl:
//   [31:0]   packet sequence
//   [244]    SOP marker (first record of a packet)
//   [255:245] reserved
// The rest of the event payload is passed through unchanged.
//
// The stale boundary uses Part 3's signed half-range comparison. Part 2's
// recovery target tracking remains unsigned, so the integrated controller
// currently assumes a recovery episode does not cross sequence wrap.
`timescale 1ns/1ps
module p4_replayer #(
    parameter int DATA_W = 256,
    parameter int SEQ_W = 32,
    parameter int SOP_BIT = 244
) (
    input  logic                 aclk,
    input  logic                 aresetn,

    // Pulse after the snapshot has been loaded into the Recovery Book.
    input  logic                 snapshot_loaded,
    input  logic [SEQ_W-1:0]     snapshot_seq,
    input  logic                 replay_pause,

    // Part 2's highest sequence queued for this recovery episode.
    input  logic [SEQ_W-1:0]     recovery_target_seq,
    input  logic                 recovery_target_valid,

    // Part 2 recovery FIFO stream.
    input  logic [DATA_W-1:0]    fifo_data,
    input  logic                 fifo_valid,
    input  logic                 fifo_last,
    output logic                 fifo_ready,

    // Recovery Book event-apply stream.
    output logic [DATA_W-1:0]    book_event_data,
    output logic                 book_event_valid,
    output logic                 book_event_last,
    input  logic                 book_event_ready,

    output logic                 replay_active,
    output logic [SEQ_W-1:0]     last_applied_seq,
    output logic                 sequence_error,
    // True only after the target sequence is applied and no FIFO beat is
    // currently pending. This is the handoff point for the switcher.
    output logic                 caught_up
);
    logic [SEQ_W-1:0] snapshot_seq_q;
    logic [SEQ_W-1:0] fifo_seq;
    logic             stale_event;
    logic             sequence_gap;
    logic             fifo_transfer;

    assign fifo_seq = fifo_data[SEQ_W-1:0];
    // Match Part 3's wrap-aware signed sequence distance comparison.
    assign stale_event = ($signed(fifo_seq - snapshot_seq_q) <= 0);
    assign caught_up = replay_active && recovery_target_valid && !fifo_valid &&
                       !sequence_error && (last_applied_seq >= recovery_target_seq);

    // Check sequence continuity on the first record of each packet. Part 1
    // marks that record with SOP; all records in a packet share its sequence.
    assign sequence_gap = fifo_data[SOP_BIT] &&
                          (fifo_seq != (last_applied_seq + {{(SEQ_W-1){1'b0}}, 1'b1}));

    always_comb begin
        book_event_data  = fifo_data;
        book_event_last  = fifo_last;
        book_event_valid = 1'b0;
        fifo_ready       = 1'b0;

        if (replay_active && !sequence_error) begin
            // Keep ready asserted while idle. Part 2 requires FIFO ready high
            // in the cycle recovery_done is sampled, so tvalid can be safely
            // masked at the recovery boundary.
            if (!fifo_valid) begin
                fifo_ready = 1'b1;
            end else if (!replay_pause && stale_event) begin
                // Events at or before the snapshot are consumed without
                // changing the Recovery Book.
                fifo_ready = 1'b1;
            end else if (!replay_pause && !sequence_gap) begin
                book_event_valid = 1'b1;
                fifo_ready = book_event_ready;
            end
        end
    end

    assign fifo_transfer = fifo_valid && fifo_ready;

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            replay_active <= 1'b0;
            snapshot_seq_q <= '0;
            last_applied_seq <= '0;
            sequence_error <= 1'b0;
        end else begin
            if (snapshot_loaded) begin
                snapshot_seq_q <= snapshot_seq;
                last_applied_seq <= snapshot_seq;
                replay_active <= 1'b1;
                sequence_error <= 1'b0;
            end

            // Stop at the first post-snapshot sequence gap. Recovery must not
            // be declared caught up or switched while this error is set.
            if (replay_active && fifo_valid && !stale_event && sequence_gap)
                sequence_error <= 1'b1;

            // A packet counts as applied only after the book accepts its final
            // record. This prevents a partially accepted packet from advancing
            // the resume sequence.
            if (fifo_transfer && !stale_event && fifo_last)
                last_applied_seq <= fifo_seq;
        end
    end
endmodule
