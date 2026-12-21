// Part 4 switch/handoff controller for Part 3's order_book_engine.
// Order: wait for loaded snapshot -> replay/catch up -> request atomic book
// switch -> wait for switch_done -> pulse recovery_done to Part 2.
`timescale 1ns/1ps
module p4_switcher #(
    parameter int SEQ_W = 32
) (
    input  logic             aclk,
    input  logic             aresetn,

    input  logic             enter_recovery,
    input  logic             snapshot_loaded,
    input  logic             caught_up,
    input  logic             sequence_error,
    input  logic [SEQ_W-1:0] last_applied_seq,
    input  logic             switch_done,
    input  logic             switch_reject,

    output logic             switch_req,
    output logic             recovery_done,
    output logic [SEQ_W-1:0] resume_seq,
    output logic             replay_pause,
    output logic             switch_error
);
    typedef enum logic [2:0] {
        WAIT_SNAPSHOT, REPLAYING, REQUEST_SWITCH, WAIT_SWITCH,
        SEND_RECOVERY_DONE, COMPLETE, FAILED
    } state_t;
    state_t state;

    assign switch_req = (state == REQUEST_SWITCH);
    assign recovery_done = (state == SEND_RECOVERY_DONE);
    assign resume_seq = last_applied_seq + {{(SEQ_W-1){1'b0}}, 1'b1};
    assign replay_pause = (state != REPLAYING);

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state <= WAIT_SNAPSHOT;
            switch_error <= 1'b0;
        end else if (enter_recovery) begin
            state <= WAIT_SNAPSHOT;
            switch_error <= 1'b0;
        end else begin
            case (state)
                WAIT_SNAPSHOT: begin
                    if (snapshot_loaded) state <= REPLAYING;
                end

                REPLAYING: begin
                    if (sequence_error) begin
                        switch_error <= 1'b1;
                        state <= FAILED;
                    end else if (caught_up) begin
                        state <= REQUEST_SWITCH;
                    end
                end

                REQUEST_SWITCH: state <= WAIT_SWITCH;

                WAIT_SWITCH: begin
                    if (switch_reject) begin
                        switch_error <= 1'b1;
                        state <= FAILED;
                    end else if (switch_done) begin
                        state <= SEND_RECOVERY_DONE;
                    end
                end

                // Part 2 samples this pulse and resume_seq on the next clock.
                SEND_RECOVERY_DONE: state <= COMPLETE;
                COMPLETE:       state <= COMPLETE;
                FAILED:         state <= FAILED;
                default:        state <= WAIT_SNAPSHOT;
            endcase
        end
    end
endmodule
