    // The descriptor still aligns a patch down to 8 bytes. Skip the prefix
    // on its first flit only, then append up to 32 real or zero-point bytes.
    logic [5:0] append_count;
    wire pad_event = state_q == ST_PREP && index_q < load_size_q && is_padding;
    wire read_event = state_q == ST_RD_DATA && rd_data_valid;
    wire append_valid = pad_event || read_event;
    wire [31:0] available = pad_event ? 32 : 32 - 32'(stream_offset_q);
    wire [31:0] remaining = pad_event ? planned_bytes : stream_bytes_left_q;
    assign append_count = append_valid ? 6'(remaining < available ? remaining : available) : 0;
    wire [255:0] data_mask = {256{1'b1}} >> (8*(32-32'(append_count)));
    wire [255:0] fragment = pad_event ? {32{pad_zp_q}} : rd_data >> (8*stream_offset_q);
    wire [511:0] merged_bytes = 512'(partial_word_q) |
                                (512'(fragment & data_mask) << (8*fill_q));
    wire [5:0] merged_count = {1'b0,fill_q} + append_count;
    wire emits_word = merged_count >= 32;
    wire event_ready = !emits_word || loader_data_ready;
    wire event_fire = append_valid && event_ready;
    assign loader_data_valid = (state_q == ST_FLUSH && fill_q != 0) ||
                               (append_valid && emits_word);
    assign loader_data = state_q == ST_FLUSH ? partial_word_q : merged_bytes[255:0];
    assign rd_data_ready = state_q == ST_RD_DATA && event_ready;
