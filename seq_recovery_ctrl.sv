// seq_recovery_ctrl.sv - Part 2 of hft_top: packet sequence check, short-term
// reordering with a wait window, gap confirmation and the recovery FIFO.
//
// Spec: "Part 2 Spec - seq_recovery_ctrl" (team doc). Summary:
//   * One decision per packet, made on its sop record, applied up to TLAST.
//   * NORMAL     : in-order -> Active, old -> drop, ahead -> FIFO + GAP_WAIT.
//   * GAP_WAIT   : wait up to cfg_wait_window cycles for the missing packet.
//                  It arrives -> forward it, then DRAIN the FIFO.
//                  Timeout or FIFO full -> confirm the gap -> RECOVERING.
//   * DRAIN      : replay buffered packets to Active while they are in order.
//   * RECOVERING : book_valid=0, everything goes to the FIFO, Part 4 pops it
//                  through m_axis_fifo and hands back recovery_done/resume_seq.
`timescale 1ns/1ps
module seq_recovery_ctrl #(
    parameter int DATA_W     = 256,
    parameter int FIFO_DEPTH = 512,
    parameter int CNT_W      = 32
) (
    input  logic              aclk,
    input  logic              aresetn,

    // Part 1 -> Part 2 event stream
    input  logic [DATA_W-1:0] s_axis_event_tdata,
    input  logic              s_axis_event_tvalid,
    input  logic              s_axis_event_tlast,
    output logic              s_axis_event_tready,

    // Part 2 -> Part 3 (Active Book)
    output logic [DATA_W-1:0] m_axis_active_tdata,
    output logic              m_axis_active_tvalid,
    output logic              m_axis_active_tlast,
    input  logic              m_axis_active_tready,

    // Part 2 -> Part 4 (recovery FIFO replay)
    output logic [DATA_W-1:0] m_axis_fifo_tdata,
    output logic              m_axis_fifo_tvalid,
    output logic              m_axis_fifo_tlast,
    input  logic              m_axis_fifo_tready,

    // configuration
    input  logic [CNT_W-1:0]  cfg_wait_window,
    input  logic              cfg_kill_on_suspect,

    // control
    output logic              book_valid,
    output logic              enter_recovery,
    output logic              kill_quotes,
    output logic [31:0]       gap_first_seq,
    output logic [31:0]       gap_last_seq,
    input  logic              recovery_done,
    input  logic [31:0]       resume_seq,

    // statistics
    output logic [CNT_W-1:0]  stat_pkts_active,
    output logic [CNT_W-1:0]  stat_drop_old,
    output logic [CNT_W-1:0]  stat_gap_suspects,
    output logic [CNT_W-1:0]  stat_reorder_resolved,
    output logic [CNT_W-1:0]  stat_recoveries,
    output logic [CNT_W-1:0]  stat_late_fill,
    output logic [CNT_W-1:0]  stat_wait_cycles,
    output logic [CNT_W-1:0]  stat_invalid_cycles,
    output logic [CNT_W-1:0]  stat_fifo_full_cycles,
    output logic [CNT_W-1:0]  stat_input_stall_cycles,
    output logic [2:0]        dbg_state
);
    // ------------------------------------------------------------ constants
    localparam int SEQ_W   = 32;
    localparam int SOP_BIT = 244;

    localparam logic [2:0] S_INIT       = 3'd0;
    localparam logic [2:0] S_NORMAL     = 3'd1;
    localparam logic [2:0] S_GAP_WAIT   = 3'd2;
    localparam logic [2:0] S_DRAIN      = 3'd3;
    localparam logic [2:0] S_RECOVERING = 3'd4;

    localparam logic [1:0] R_ACTIVE = 2'd0;
    localparam logic [1:0] R_FIFO   = 2'd1;
    localparam logic [1:0] R_DROP   = 2'd2;

    localparam logic [1:0] D_FWD     = 2'd0;
    localparam logic [1:0] D_DISCARD = 2'd1;
    localparam logic [1:0] D_STOP    = 2'd2;
    localparam logic [1:0] D_EMPTY   = 2'd3;

    function automatic logic [CNT_W-1:0] sat_inc(input logic [CNT_W-1:0] v);
        return (&v) ? v : v + 1'b1;
    endfunction

    // ------------------------------------------------------------ registers
    logic [2:0]       state;
    logic [SEQ_W-1:0] exp_seq;
    logic             mid_pkt;
    logic [1:0]       route_q;
    logic [SEQ_W-1:0] seq_q;
    logic             drain_mid;
    logic [1:0]       drain_q;
    logic             drain_from_wait;
    logic [CNT_W-1:0] timer;
    logic             done_pending;
    logic [SEQ_W-1:0] resume_q;

    // ------------------------------------------------------------ FIFO
    logic               fifo_wr, fifo_rd, fifo_empty, fifo_full;
    logic [DATA_W:0]    fifo_dout;
    logic [SEQ_W-1:0]   head_seq;
    logic               head_last;

    p2_fifo #(.W(DATA_W + 1), .DEPTH(FIFO_DEPTH)) u_fifo (
        .clk     (aclk),
        .rst_n   (aresetn),
        .wr_en   (fifo_wr),
        .wr_data ({s_axis_event_tlast, s_axis_event_tdata}),
        .rd_en   (fifo_rd),
        .rd_data (fifo_dout),
        .empty   (fifo_empty),
        .full    (fifo_full)
    );

    assign head_seq  = fifo_dout[SEQ_W-1:0];
    assign head_last = fifo_dout[DATA_W];

    // ------------------------------------------------------------ decisions
    logic [SEQ_W-1:0] in_seq, cur_seq;
    logic [1:0]       route_now, cur_route, drain_now, drain_cls;
    logic             apply_done, in_fire, pkt_end, drain_pop, blocking, confirm_wait;

    assign in_seq = s_axis_event_tdata[SEQ_W-1:0];

    always_comb begin
        case (state)
            S_INIT:                route_now = R_ACTIVE;
            S_NORMAL, S_GAP_WAIT:  route_now = (in_seq == exp_seq) ? R_ACTIVE :
                                               (in_seq <  exp_seq) ? R_DROP : R_FIFO;
            default:               route_now = R_FIFO;
        endcase
    end

    assign cur_route  = mid_pkt ? route_q : route_now;
    assign cur_seq    = mid_pkt ? seq_q   : in_seq;
    assign apply_done = (state == S_RECOVERING) && done_pending && !mid_pkt;

    always_comb begin
        if (fifo_empty)               drain_now = D_EMPTY;
        else if (head_seq == exp_seq) drain_now = D_FWD;
        else if (head_seq <  exp_seq) drain_now = D_DISCARD;
        else                          drain_now = D_STOP;
    end
    assign drain_cls = drain_mid ? drain_q : drain_now;

    // ------------------------------------------------------------ handshakes
    always_comb begin
        if (state == S_DRAIN || apply_done) s_axis_event_tready = 1'b0;
        else begin
            case (cur_route)
                R_ACTIVE: s_axis_event_tready = m_axis_active_tready;
                R_FIFO:   s_axis_event_tready = !fifo_full;
                default:  s_axis_event_tready = 1'b1;
            endcase
        end
    end
    assign in_fire = s_axis_event_tvalid && s_axis_event_tready;
    assign pkt_end = in_fire && s_axis_event_tlast;

    always_comb begin
        if (state == S_DRAIN) begin
            m_axis_active_tvalid = (drain_cls == D_FWD);
            m_axis_active_tdata  = fifo_dout[DATA_W-1:0];
            m_axis_active_tlast  = head_last;
        end else begin
            m_axis_active_tvalid = s_axis_event_tvalid && (cur_route == R_ACTIVE) && !apply_done;
            m_axis_active_tdata  = s_axis_event_tdata;
            m_axis_active_tlast  = s_axis_event_tlast;
        end
    end

    // Masked in the recovery_done cycle as well, so a packet written to the
    // FIFO just as Part 4 finishes is never offered and then withdrawn.
    // Contract: Part 4 keeps m_axis_fifo_tready high in the cycle before it
    // pulses recovery_done (so tvalid is never left stalled when it drops).
    assign m_axis_fifo_tvalid = (state == S_RECOVERING) && !fifo_empty && !done_pending && !recovery_done;
    assign m_axis_fifo_tdata  = fifo_dout[DATA_W-1:0];
    assign m_axis_fifo_tlast  = head_last;

    assign fifo_wr   = in_fire && (cur_route == R_FIFO);
    assign drain_pop = (state == S_DRAIN) &&
                       (((drain_cls == D_FWD) && m_axis_active_tready) || (drain_cls == D_DISCARD));
    assign fifo_rd   = drain_pop || (m_axis_fifo_tvalid && m_axis_fifo_tready);

    // Never time out while the packet we are waiting for is at the input or
    // being forwarded: that keeps m_axis_active stable (AXI rule).
    assign blocking     = (mid_pkt && route_q == R_ACTIVE) ||
                          (s_axis_event_tvalid && !mid_pkt && route_now == R_ACTIVE);
    assign confirm_wait = (state == S_GAP_WAIT) &&
                          ((timer >= cfg_wait_window) || fifo_full) && !blocking;

    assign dbg_state = state;

    // ------------------------------------------------------------ sequential
    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            state           <= S_INIT;
            exp_seq         <= '0;
            mid_pkt         <= 1'b0;
            route_q         <= R_ACTIVE;
            seq_q           <= '0;
            drain_mid       <= 1'b0;
            drain_q         <= D_FWD;
            drain_from_wait <= 1'b0;
            timer           <= '0;
            done_pending    <= 1'b0;
            resume_q        <= '0;
            book_valid      <= 1'b0;
            enter_recovery  <= 1'b0;
            kill_quotes     <= 1'b0;
            gap_first_seq   <= '0;
            gap_last_seq    <= '0;
            stat_pkts_active        <= '0;
            stat_drop_old           <= '0;
            stat_gap_suspects       <= '0;
            stat_reorder_resolved   <= '0;
            stat_recoveries         <= '0;
            stat_late_fill          <= '0;
            stat_wait_cycles        <= '0;
            stat_invalid_cycles     <= '0;
            stat_fifo_full_cycles   <= '0;
            stat_input_stall_cycles <= '0;
        end else begin
            enter_recovery <= 1'b0;
            kill_quotes    <= 1'b0;

            // per-cycle counters
            if (state == S_GAP_WAIT)                 stat_wait_cycles        <= sat_inc(stat_wait_cycles);
            if (!book_valid && state != S_INIT)      stat_invalid_cycles     <= sat_inc(stat_invalid_cycles);
            if (fifo_full)                           stat_fifo_full_cycles   <= sat_inc(stat_fifo_full_cycles);
            if (s_axis_event_tvalid && !s_axis_event_tready)
                                                     stat_input_stall_cycles <= sat_inc(stat_input_stall_cycles);

            // hand-back from Part 4 is latched and applied at a packet boundary
            if (recovery_done && state == S_RECOVERING) begin
                done_pending <= 1'b1;
                resume_q     <= resume_seq;
            end

            // input packet tracking
            if (in_fire) begin
                if (!mid_pkt) begin
                    route_q <= route_now;
                    seq_q   <= in_seq;
                    if (state == S_RECOVERING && in_seq >= gap_first_seq && in_seq <= gap_last_seq)
                        stat_late_fill <= sat_inc(stat_late_fill);
                end
                mid_pkt <= !s_axis_event_tlast;
            end

            if (state == S_GAP_WAIT) timer <= timer + 1'b1;

            // An old packet may finish being dropped after a state change
            // (e.g. a gap confirmed mid-packet), so count it here.
            if (pkt_end && cur_route == R_DROP) stat_drop_old <= sat_inc(stat_drop_old);

            // DRAIN pops (only active in S_DRAIN)
            if (drain_pop) begin
                if (!drain_mid) drain_q <= drain_now;
                drain_mid <= !head_last;
                if (head_last) begin
                    if (drain_cls == D_FWD) begin
                        exp_seq          <= exp_seq + 1'b1;
                        stat_pkts_active <= sat_inc(stat_pkts_active);
                    end else begin
                        stat_drop_old    <= sat_inc(stat_drop_old);
                    end
                end
            end

            case (state)
                S_INIT: begin
                    if (pkt_end) begin
                        exp_seq          <= cur_seq + 1'b1;
                        state            <= S_NORMAL;
                        book_valid       <= 1'b1;
                        stat_pkts_active <= sat_inc(stat_pkts_active);
                    end
                end

                S_NORMAL: begin
                    if (pkt_end) begin
                        case (cur_route)
                            R_ACTIVE: begin
                                exp_seq          <= exp_seq + 1'b1;
                                stat_pkts_active <= sat_inc(stat_pkts_active);
                            end
                            R_DROP: ; // counted below, for every state
                            default: begin // R_FIFO: packet ahead of exp_seq
                                if (cfg_wait_window == '0) begin
                                    gap_first_seq   <= exp_seq;
                                    gap_last_seq    <= cur_seq - 1'b1;
                                    book_valid      <= 1'b0;
                                    enter_recovery  <= 1'b1;
                                    kill_quotes     <= 1'b1;
                                    done_pending    <= 1'b0;
                                    stat_recoveries <= sat_inc(stat_recoveries);
                                    state           <= S_RECOVERING;
                                end else begin
                                    state             <= S_GAP_WAIT;
                                    timer             <= '0;
                                    stat_gap_suspects <= sat_inc(stat_gap_suspects);
                                    if (cfg_kill_on_suspect) kill_quotes <= 1'b1;
                                end
                            end
                        endcase
                    end
                end

                S_GAP_WAIT: begin
                    if (confirm_wait) begin
                        gap_first_seq   <= exp_seq;
                        gap_last_seq    <= head_seq - 1'b1;
                        book_valid      <= 1'b0;
                        enter_recovery  <= 1'b1;
                        kill_quotes     <= 1'b1;
                        done_pending    <= 1'b0;
                        stat_recoveries <= sat_inc(stat_recoveries);
                        state           <= S_RECOVERING;
                    end else if (pkt_end) begin
                        if (cur_route == R_ACTIVE) begin
                            exp_seq          <= exp_seq + 1'b1;
                            stat_pkts_active <= sat_inc(stat_pkts_active);
                            if (!fifo_empty && head_seq <= exp_seq + 1'b1) begin
                                state           <= S_DRAIN;
                                drain_from_wait <= 1'b1;
                            end
                        end
                    end
                end

                S_DRAIN: begin
                    if (!drain_mid) begin
                        if (drain_now == D_EMPTY) begin
                            state <= S_NORMAL;
                            if (drain_from_wait) stat_reorder_resolved <= sat_inc(stat_reorder_resolved);
                        end else if (drain_now == D_STOP) begin
                            state <= S_GAP_WAIT;
                            if (!drain_from_wait) begin
                                timer             <= '0;
                                drain_from_wait   <= 1'b1;
                                stat_gap_suspects <= sat_inc(stat_gap_suspects);
                                if (cfg_kill_on_suspect) kill_quotes <= 1'b1;
                            end
                        end
                    end
                end

                S_RECOVERING: begin
                    if (apply_done) begin
                        exp_seq         <= resume_q;
                        timer           <= '0;
                        book_valid      <= 1'b1;
                        done_pending    <= 1'b0;
                        drain_from_wait <= 1'b0;
                        state           <= fifo_empty ? S_NORMAL : S_DRAIN;
                    end
                end

                default: state <= S_INIT;
            endcase
        end
    end
endmodule
