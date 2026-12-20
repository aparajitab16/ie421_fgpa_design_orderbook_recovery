`timescale 1ns/1ps

// Part 1 of hft_top. Inputs are CME MDP 3.0 UDP payloads, one byte per
// transfer. Event records follow the project's 256-bit Part 1 / Part 2 format.
module cme_ingest #(
    parameter int MAX_PACKET_BYTES = 1472, // UDP payload buffer per feed, at least 24 bytes.
    parameter int DEDUP_INDEX_BITS = 10    // Window size is 2**DEDUP_INDEX_BITS, with at least one index bit.
) (
    input  logic         aclk,
    input  logic         aresetn,

    input  logic [7:0]   s_axis_a_tdata,
    input  logic         s_axis_a_tvalid,
    input  logic         s_axis_a_tlast,
    output logic         s_axis_a_tready,

    input  logic [7:0]   s_axis_b_tdata,
    input  logic         s_axis_b_tvalid,
    input  logic         s_axis_b_tlast,
    output logic         s_axis_b_tready,

    output logic [255:0] m_axis_event_tdata,
    output logic         m_axis_event_tvalid,
    output logic         m_axis_event_tlast,
    input  logic         m_axis_event_tready
);

    localparam int PACKET_HEADER_BYTES = 12;
    localparam int MESSAGE_HEADER_BYTES = 10;
    localparam int UPDATE_ROOT_BYTES = 11;
    localparam int SHORT_DIM_BYTES = 3;
    localparam int LONG_DIM_BYTES = 8;
    localparam int MBO47_STRIDE = 40;
    localparam int MBP46_STRIDE = 32;
    localparam int MBO46_STRIDE = 24;
    localparam int MBO47_FIELDS_BYTES = 34;
    localparam int MBO46_FIELDS_BYTES = 22;
    localparam int MBP46_FIELDS_BYTES = 27;

    // The shortest order entry is 24 bytes. This bound also covers packets
    // with several messages, since their headers consume additional bytes.
    localparam int MAX_RECORDS = MAX_PACKET_BYTES / MBO46_STRIDE;
    localparam int DEDUP_DEPTH = 1 << DEDUP_INDEX_BITS;
    localparam int DEDUP_BACKTRACK = DEDUP_DEPTH - 1;
    typedef logic [$clog2(MAX_PACKET_BYTES+1)-1:0] packet_offset_t;
    typedef logic [$clog2(MAX_PACKET_BYTES)-1:0] rx_addr_t;
    typedef logic [$clog2(MAX_RECORDS+1)-1:0] record_index_t;

    typedef enum logic [4:0] {
        IDLE, START_PACKET, FETCH, PACKET_HEADER, MESSAGE_HEADER, UPDATE_ROOT,
        GROUP_47, LEVEL_GROUP_46, ORDER_GROUP_46, ENTRY_47, ENTRY_46,
        REFERENCED_LEVEL, ACCEPT_ORDER, SEQUENCE_LOOKUP, COMMIT, OUTPUT, REJECT
    } state_t;

    state_t state, after_fetch;
    logic lane, older_is_b;
    logic [1:0] rx_full, rx_complete, rx_release;
    packet_offset_t rx_length [0:1];
    logic [7:0] rx_read_data [0:1];
    logic rx_read_enable;
    rx_addr_t rx_read_address;

    // One packet buffer per feed. Each has one synchronous read port and
    // one write port. An overlength packet is drained through its TLAST.
    for (genvar feed = 0; feed < 2; feed++) begin : receive
        localparam logic IS_B = (feed == 1);

        logic [7:0] bytes [0:MAX_PACKET_BYTES-1];
        packet_offset_t write_index;
        logic discard, valid, last, ready, transfer;
        logic [7:0] data;

        assign data = IS_B ? s_axis_b_tdata : s_axis_a_tdata;
        assign valid = IS_B ? s_axis_b_tvalid : s_axis_a_tvalid;
        assign last = IS_B ? s_axis_b_tlast : s_axis_a_tlast;
        assign ready = aresetn && !rx_full[feed];
        assign transfer = valid && ready;
        assign rx_complete[feed] = transfer && last && !discard;
        assign rx_release[feed] = (lane == IS_B) && ((state == COMMIT) || (state == REJECT));

        if (IS_B) begin : b_ready
            assign s_axis_b_tready = ready;
        end else begin : a_ready
            assign s_axis_a_tready = ready;
        end

        always_ff @(posedge aclk) begin
            if (transfer && !discard)
                bytes[rx_addr_t'(write_index)] <= data;
            if (rx_read_enable && lane == IS_B)
                rx_read_data[feed] <= bytes[rx_read_address];
        end

        always_ff @(posedge aclk) begin
            if (!aresetn) begin
                write_index <= '0;
                rx_length[feed] <= '0;
                rx_full[feed] <= 1'b0;
                discard <= 1'b0;
            end else begin
                if (rx_release[feed])
                    rx_full[feed] <= 1'b0;
                if (transfer) begin
                    if (last) begin
                        write_index <= '0;
                        discard <= 1'b0;
                        if (!discard) begin
                            rx_length[feed] <= write_index + 1'b1;
                            rx_full[feed] <= 1'b1;
                        end
                    end else if (!discard) begin
                        if (write_index == packet_offset_t'(MAX_PACKET_BYTES - 1))
                            discard <= 1'b1;
                        else
                            write_index <= write_index + 1'b1;
                    end
                end
            end
        end
    end

    // Preserve completion order between the buffered packets. A wins a tie.
    always_ff @(posedge aclk) begin
        if (!aresetn)
            older_is_b <= 1'b0;
        else if (rx_complete[0])
            older_is_b <= !rx_complete[1] && rx_full[1] && !rx_release[1];
        else if (rx_complete[1])
            older_is_b <= !rx_full[0] || rx_release[0];
    end

    packet_offset_t packet_length, fetch_start;
    logic [5:0] fetch_bytes, issued_bytes, received_bytes;
    logic read_pending;
    logic [MBO47_FIELDS_BYTES*8-1:0] fields;

    assign rx_read_enable = (state == FETCH) && (issued_bytes < fetch_bytes);
    assign rx_read_address = rx_addr_t'(fetch_start) + rx_addr_t'(issued_bytes);

    // Read only the bytes needed by the next parser state, in wire order.
    task automatic fetch(input int unsigned offset, input int unsigned count,
                         input state_t destination);
        fetch_start <= packet_offset_t'(offset);
        fetch_bytes <= 6'(count);
        issued_bytes <= '0;
        received_bytes <= '0;
        after_fetch <= destination;
        state <= FETCH;
    endtask

    task automatic next_message(input int unsigned offset);
        if (offset == int'(packet_length))
            state <= SEQUENCE_LOOKUP;
        else if (offset + MESSAGE_HEADER_BYTES <= int'(packet_length))
            fetch(offset, MESSAGE_HEADER_BYTES, MESSAGE_HEADER);
        else
            state <= REJECT;
    endtask

    logic [31:0] packet_sequence;
    logic [63:0] sending_time;
    packet_offset_t message_end, group_offset, entry_offset, level_entries_start;
    logic template_46;
    logic [7:0] level_count, entries_left;

    logic [63:0] order_id, order_price;
    logic [31:0] order_instrument, order_qty;
    logic [7:0] order_action, order_side;
    logic order_valid;
    logic [2:0] event_action;
    logic [31:0] event_qty;

    assign order_valid = (order_action <= 8'd2) &&
                         ((order_side == 8'h30) || (order_side == 8'h31)) &&
                         (order_id != 64'hffff_ffff_ffff_ffff) &&
                         ((order_action == 8'd2) ||
                          ((order_price != 64'h7fff_ffff_ffff_ffff) &&
                           (order_qty < 32'h7fff_ffff)));
    assign event_action = {1'b0, order_action[1:0]} + 3'd1;
    assign event_qty = (order_action == 8'd2) ? 32'd0 : order_qty;

    // A tagged sliding window permits late packets within DEDUP_DEPTH
    // sequence numbers. Extend the sequence so tags from before a 32-bit
    // wrap cannot match a new arrival of the same wire sequence.
    logic [DEDUP_DEPTH-1:0] sequence_valid;
    logic [63:DEDUP_INDEX_BITS] sequence_tags [0:DEDUP_DEPTH-1];
    logic [63:DEDUP_INDEX_BITS] read_tag;
    logic highest_valid;
    logic [63:0] highest_sequence, extended_sequence;
    logic signed [31:0] sequence_delta;
    logic [DEDUP_INDEX_BITS-1:0] sequence_index;
    logic too_old, duplicate, publish_packet;

    assign sequence_index = packet_sequence[DEDUP_INDEX_BITS-1:0];
    assign sequence_delta = $signed(packet_sequence - highest_sequence[31:0]);
    assign extended_sequence = highest_valid
        ? highest_sequence + {{32{sequence_delta[31]}}, sequence_delta}
        : {32'd0, packet_sequence};
    assign too_old = highest_valid && (sequence_delta < -DEDUP_BACKTRACK);
    assign duplicate = sequence_valid[sequence_index] &&
                       (read_tag == extended_sequence[63:DEDUP_INDEX_BITS]);
    assign publish_packet = (state == COMMIT) && !too_old && !duplicate;

    always_ff @(posedge aclk) begin
        if (state == SEQUENCE_LOOKUP)
            read_tag <= sequence_tags[sequence_index];
        if (publish_packet)
            sequence_tags[sequence_index] <= extended_sequence[63:DEDUP_INDEX_BITS];
    end

    always_ff @(posedge aclk) begin
        if (!aresetn) begin
            highest_valid <= 1'b0;
            highest_sequence <= '0;
            sequence_valid <= '0;
        end else if (publish_packet) begin
            if (!highest_valid || sequence_delta > 0)
                highest_sequence <= extended_sequence;
            highest_valid <= 1'b1;
            sequence_valid[sequence_index] <= 1'b1;
        end
    end

    // Stage the decoded payloads until the whole datagram passes validation.
    // The sequence and SOP are added at output. A zero-record packet gets
    // one synthetic NO_BOOK_UPDATE record.
    logic [195:0] event_records [0:MAX_RECORDS-1];
    logic [195:0] output_payload;
    record_index_t record_count, output_index;
    logic output_transfer, write_record, read_record;
    record_index_t record_read_index;

    assign write_record = (state == ACCEPT_ORDER) && order_valid &&
                          (record_count < record_index_t'(MAX_RECORDS));
    assign output_transfer = m_axis_event_tvalid && m_axis_event_tready;
    assign read_record = (publish_packet && (record_count != 0)) ||
                         (output_transfer && !m_axis_event_tlast);
    assign record_read_index = (state == COMMIT) ? '0 : output_index + 1'b1;

    always_ff @(posedge aclk) begin
        if (write_record)
            event_records[record_count] <= {order_side[0], event_action, event_qty,
                                            order_price, order_id, order_instrument};
        if (read_record)
            output_payload <= event_records[record_read_index];
    end

    assign m_axis_event_tvalid = aresetn && (state == OUTPUT);
    assign m_axis_event_tlast = m_axis_event_tvalid &&
                                ((record_count == 0) || (output_index == record_count - 1'b1));
    assign m_axis_event_tdata = {11'd0, (output_index == 0),
                                 ((record_count == 0) ? 196'd0 : output_payload),
                                 16'd0, packet_sequence};

    always_ff @(posedge aclk) begin : parser
        int unsigned message_size, root_size, message_limit, next_group;
        int unsigned num_entries, next_entry, reference_id;

        if (!aresetn) begin
            state <= IDLE;
            lane <= 1'b0;
            read_pending <= 1'b0;
            packet_sequence <= '0;
            record_count <= '0;
            output_index <= '0;
        end else begin
            read_pending <= rx_read_enable;
            case (state)
                IDLE: begin
                    record_count <= '0;
                    if (|rx_full) begin
                        if (rx_full[1] && (!rx_full[0] || older_is_b)) begin
                            lane <= 1'b1;
                            packet_length <= rx_length[1];
                        end else begin
                            lane <= 1'b0;
                            packet_length <= rx_length[0];
                        end
                        state <= START_PACKET;
                    end
                end

                START_PACKET: begin
                    if (packet_length < packet_offset_t'(PACKET_HEADER_BYTES + MESSAGE_HEADER_BYTES))
                        state <= REJECT;
                    else
                        fetch(0, PACKET_HEADER_BYTES, PACKET_HEADER);
                end

                FETCH: begin
                    if (rx_read_enable)
                        issued_bytes <= issued_bytes + 1'b1;
                    if (read_pending) begin
                        fields[8*received_bytes +: 8] <= rx_read_data[lane];
                        received_bytes <= received_bytes + 1'b1;
                        if (received_bytes + 1'b1 == fetch_bytes)
                            state <= after_fetch;
                    end
                end

                PACKET_HEADER: begin
                    packet_sequence <= fields[31:0];
                    sending_time <= fields[95:32];
                    next_message(PACKET_HEADER_BYTES);
                end

                MESSAGE_HEADER: begin
                    message_size = int'(fields[15:0]);
                    root_size = int'(fields[31:16]);
                    message_limit = int'(fetch_start) + message_size;
                    if (message_size < MESSAGE_HEADER_BYTES ||
                        message_limit > int'(packet_length) ||
                        root_size > message_size - MESSAGE_HEADER_BYTES ||
                        fields[63:48] != 16'd1 ||
                        (fields[79:64] != 16'd12 && fields[79:64] != 16'd13)) begin
                        state <= REJECT;
                    end else begin
                        case (fields[47:32])
                            16'd12: begin
                                if (message_size == MESSAGE_HEADER_BYTES)
                                    next_message(message_limit);
                                else
                                    state <= REJECT;
                            end
                            16'd46, 16'd47: begin
                                if (root_size != UPDATE_ROOT_BYTES ||
                                    message_size < MESSAGE_HEADER_BYTES + UPDATE_ROOT_BYTES + SHORT_DIM_BYTES) begin
                                    state <= REJECT;
                                end else begin
                                    template_46 <= (fields[47:32] == 16'd46);
                                    message_end <= packet_offset_t'(message_limit);
                                    group_offset <= packet_offset_t'(int'(fetch_start) +
                                                                    MESSAGE_HEADER_BYTES + UPDATE_ROOT_BYTES);
                                    fetch(int'(fetch_start) + MESSAGE_HEADER_BYTES, 8, UPDATE_ROOT);
                                end
                            end
                            default: next_message(message_limit);
                        endcase
                    end
                end

                UPDATE_ROOT: begin
                    if (fields[63:0] > sending_time)
                        state <= REJECT;
                    else if (template_46)
                        fetch(int'(group_offset), SHORT_DIM_BYTES, LEVEL_GROUP_46);
                    else
                        fetch(int'(group_offset), SHORT_DIM_BYTES, GROUP_47);
                end

                GROUP_47: begin
                    num_entries = int'(fields[23:16]);
                    next_entry = int'(fetch_start) + SHORT_DIM_BYTES;
                    if (fields[15:0] != 16'(MBO47_STRIDE) ||
                        next_entry + num_entries * MBO47_STRIDE != int'(message_end))
                        state <= REJECT;
                    else if (num_entries == 0)
                        next_message(int'(message_end));
                    else begin
                        entries_left <= 8'(num_entries);
                        entry_offset <= packet_offset_t'(next_entry);
                        fetch(next_entry, MBO47_FIELDS_BYTES, ENTRY_47);
                    end
                end

                LEVEL_GROUP_46: begin
                    num_entries = int'(fields[23:16]);
                    next_entry = int'(fetch_start) + SHORT_DIM_BYTES;
                    next_group = next_entry + num_entries * MBP46_STRIDE;
                    if (fields[15:0] != 16'(MBP46_STRIDE) ||
                        next_group + LONG_DIM_BYTES > int'(message_end))
                        state <= REJECT;
                    else begin
                        level_entries_start <= packet_offset_t'(next_entry);
                        level_count <= 8'(num_entries);
                        fetch(next_group, LONG_DIM_BYTES, ORDER_GROUP_46);
                    end
                end

                ORDER_GROUP_46: begin
                    num_entries = int'(fields[63:56]);
                    next_entry = int'(fetch_start) + LONG_DIM_BYTES;
                    if (fields[15:0] != 16'(MBO46_STRIDE) ||
                        next_entry + num_entries * MBO46_STRIDE != int'(message_end))
                        state <= REJECT;
                    else if (num_entries == 0)
                        next_message(int'(message_end));
                    else begin
                        entries_left <= 8'(num_entries);
                        entry_offset <= packet_offset_t'(next_entry);
                        fetch(next_entry, MBO46_FIELDS_BYTES, ENTRY_46);
                    end
                end

                ENTRY_47: begin
                    // OrderID and price are full-width wire bit patterns.
                    order_id <= fields[63:0];
                    order_price <= fields[191:128];
                    order_qty <= fields[223:192];
                    order_instrument <= fields[255:224];
                    order_action <= fields[263:256];
                    order_side <= fields[271:264];
                    state <= ACCEPT_ORDER;
                end

                ENTRY_46: begin
                    reference_id = int'(fields[167:160]);
                    if (reference_id == 0 || reference_id > int'(level_count))
                        state <= REJECT;
                    else begin
                        order_id <= fields[63:0];
                        order_qty <= fields[159:128];
                        order_action <= fields[175:168];
                        fetch(int'(level_entries_start) + (reference_id - 1) * MBP46_STRIDE,
                              MBP46_FIELDS_BYTES, REFERENCED_LEVEL);
                    end
                end

                REFERENCED_LEVEL: begin
                    order_price <= fields[63:0];
                    order_instrument <= fields[127:96];
                    order_side <= fields[215:208];
                    state <= ACCEPT_ORDER;
                end

                ACCEPT_ORDER: begin
                    if (!write_record)
                        state <= REJECT;
                    else begin
                        record_count <= record_count + 1'b1;
                        if (entries_left == 8'd1)
                            next_message(int'(message_end));
                        else begin
                            entries_left <= entries_left - 1'b1;
                            if (template_46) begin
                                next_entry = int'(entry_offset) + MBO46_STRIDE;
                                fetch(next_entry, MBO46_FIELDS_BYTES, ENTRY_46);
                            end else begin
                                next_entry = int'(entry_offset) + MBO47_STRIDE;
                                fetch(next_entry, MBO47_FIELDS_BYTES, ENTRY_47);
                            end
                            entry_offset <= packet_offset_t'(next_entry);
                        end
                    end
                end

                SEQUENCE_LOOKUP: state <= COMMIT;

                COMMIT: begin
                    output_index <= '0;
                    if (publish_packet)
                        state <= OUTPUT;
                    else
                        state <= IDLE;
                end

                OUTPUT: begin
                    if (output_transfer) begin
                        if (m_axis_event_tlast)
                            state <= IDLE;
                        else
                            output_index <= output_index + 1'b1;
                    end
                end

                REJECT: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
endmodule
