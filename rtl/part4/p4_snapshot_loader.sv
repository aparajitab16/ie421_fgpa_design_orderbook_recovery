// Part 4 snapshot loader.
//
// Accepts one snapshot header followed by zero or more book-state records,
// then forwards those records to the Recovery Book's load interface.
// Snapshot records are book state (not live market-data events); DATA_W is
// therefore configurable to match the Part 3 load port. The default 196-bit
// width matches cme_ingest's decoded order payload.
//
// The snapshot source must hold header/data valid and payload stable until
// the corresponding ready/valid handshake. The Recovery Book should clear
// its recovery state when book_load_start is asserted, and accept book_load_seq
// as the sequence represented by the loaded snapshot.
// Note: adapter with explicit book_load_* ports default data width is 196 bits (adjust if part 3 has a different load format)
`timescale 1ns/1ps
module p4_snapshot_loader #(
    parameter int DATA_W = 196
) (
    input  logic              aclk,
    input  logic              aresetn,

    // Start one snapshot transaction. The source presents a header, then
    // snapshot records. snapshot_empty marks a valid snapshot with no records.
    input  logic              snapshot_valid,
    output logic              snapshot_ready,
    input  logic [31:0]       snapshot_seq,
    input  logic              snapshot_empty,

    input  logic [DATA_W-1:0] snapshot_data,
    input  logic              snapshot_data_valid,
    output logic              snapshot_data_ready,
    input  logic              snapshot_data_last,

    // Load port for Part 3's Recovery Book.
    output logic              book_load_start,
    output logic [31:0]       book_load_seq,
    output logic [DATA_W-1:0] book_load_data,
    output logic              book_load_valid,
    input  logic              book_load_ready,
    output logic              book_load_last,

    // One-cycle pulse after the full snapshot has been accepted by the book.
    output logic              snapshot_loaded
);
    typedef enum logic [1:0] {IDLE, LOAD_START, LOAD_DATA, LOAD_DONE} state_t;
    state_t state;
    logic [31:0] seq_q;
    logic empty_q;

    assign snapshot_ready      = (state == IDLE);
    assign snapshot_data_ready = (state == LOAD_DATA) && book_load_ready;
    assign book_load_start     = (state == LOAD_START);
    assign book_load_seq       = seq_q;
    assign book_load_valid     = (state == LOAD_DATA) && snapshot_data_valid;
    assign book_load_data      = snapshot_data;
    assign book_load_last      = snapshot_data_last;
    assign snapshot_loaded     = (state == LOAD_DONE);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state <= IDLE;
            seq_q <= '0;
            empty_q <= 1'b0;
        end else begin
            case (state)
                IDLE: begin
                    if (snapshot_valid && snapshot_ready) begin
                        seq_q <= snapshot_seq;
                        empty_q <= snapshot_empty;
                        state <= LOAD_START;
                    end
                end

                LOAD_START: begin
                    // Give the book one full cycle to clear/initialize its
                    // recovery state before the first record is presented.
                    if (empty_q)
                        state <= LOAD_DONE;
                    else
                        state <= LOAD_DATA;
                end

                LOAD_DATA: begin
                    if (snapshot_data_valid && snapshot_data_ready && snapshot_data_last)
                        state <= LOAD_DONE;
                end

                LOAD_DONE: state <= IDLE;
                default:   state <= IDLE;
            endcase
        end
    end
endmodule
