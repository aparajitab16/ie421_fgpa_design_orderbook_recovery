// Adapts p4_snapshot_loader's packed 196-bit order records to Part 3's
// recovery-book protocol: BEGIN(S), one rec_snap per live order, END(S).
// snapshot_loaded pulses only after the Part 3 END control handshake.
`timescale 1ns/1ps
module p4_snapshot_book_adapter #(
    parameter int PW = 64
) (
    input  logic          aclk,
    input  logic          aresetn,

    // Source side: connect to p4_snapshot_loader's book_load_* outputs.
    input  logic          snapshot_start,
    input  logic [31:0]   snapshot_seq,
    input  logic [195:0]  snapshot_record,
    input  logic          snapshot_record_valid,
    output logic          snapshot_record_ready,
    input  logic          snapshot_record_last,
    input  logic          snapshot_stream_done,

    // Part 3 recovery-book control and order snapshot ports.
    output logic          rec_ctl_valid,
    input  logic          rec_ctl_ready,
    output logic          rec_ctl_op,       // 0 BEGIN(S), 1 END(S)
    output logic [31:0]   rec_ctl_seq,
    output logic          rec_snap_valid,
    input  logic          rec_snap_ready,
    output logic [63:0]   rec_snap_oid,
    output logic          rec_snap_side,
    output logic [PW-1:0] rec_snap_price,
    output logic [31:0]   rec_snap_qty,
    output logic [31:0]   rec_snap_instr,

    // Connect this pulse to the replayer/switcher snapshot_loaded inputs.
    output logic          snapshot_loaded
);
    typedef enum logic [2:0] {IDLE, SEND_BEGIN, LOAD_ORDERS, SEND_END,
                              WAIT_END_DONE, COMPLETE} state_t;
    state_t state;
    logic [31:0] seq_q;
    logic stream_done_seen;
    logic end_busy_seen;

    assign rec_ctl_valid = (state == SEND_BEGIN) || (state == SEND_END);
    assign rec_ctl_op = (state == SEND_END);
    assign rec_ctl_seq = seq_q;

    assign rec_snap_valid = (state == LOAD_ORDERS) && snapshot_record_valid;
    assign snapshot_record_ready = (state == LOAD_ORDERS) && rec_snap_ready;

    // Packed record matches cme_ingest's 196-bit payload:
    // {side, action[2:0], qty[31:0], price[63:0], oid[63:0], instr[31:0]}.
    // Snapshot rows are live orders, so action is not needed by rec_snap.
    assign rec_snap_side  = snapshot_record[195];
    assign rec_snap_qty   = snapshot_record[160 +: 32];
    assign rec_snap_price = snapshot_record[96 +: PW];
    assign rec_snap_oid   = snapshot_record[32 +: 64];
    assign rec_snap_instr = snapshot_record[0 +: 32];

    assign snapshot_loaded = (state == COMPLETE);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state <= IDLE;
            seq_q <= '0;
            stream_done_seen <= 1'b0;
            end_busy_seen <= 1'b0;
        end else begin
            if (snapshot_stream_done && state != IDLE)
                stream_done_seen <= 1'b1;

            case (state)
                IDLE: begin
                    if (snapshot_start) begin
                        seq_q <= snapshot_seq;
                        stream_done_seen <= 1'b0;
                        state <= SEND_BEGIN;
                    end
                end

                SEND_BEGIN: begin
                    if (rec_ctl_valid && rec_ctl_ready)
                        state <= LOAD_ORDERS;
                end

                LOAD_ORDERS: begin
                    if (snapshot_record_valid && snapshot_record_ready && snapshot_record_last)
                        state <= SEND_END;
                    else if ((stream_done_seen || snapshot_stream_done) && !snapshot_record_valid)
                        state <= SEND_END; // valid empty snapshot
                end

                SEND_END: begin
                    if (rec_ctl_valid && rec_ctl_ready) begin
                        end_busy_seen <= 1'b0;
                        state <= WAIT_END_DONE;
                    end
                end

                WAIT_END_DONE: begin
                    // Part 3 accepts END while idle, then spends a cycle in
                    // S_CTLEND to stamp last_seq. Wait for ready to fall and
                    // return before announcing that the snapshot is usable.
                    if (!rec_ctl_ready)
                        end_busy_seen <= 1'b1;
                    else if (end_busy_seen) begin
                        end_busy_seen <= 1'b0;
                        state <= COMPLETE;
                    end
                end

                COMPLETE: begin
                    state <= IDLE;
                    stream_done_seen <= 1'b0;
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
