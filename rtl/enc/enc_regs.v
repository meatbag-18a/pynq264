// Register block of the mode A encoder on M_AXI_GP0 (0x43C10000), in FCLK0: the map of
// docs/encoder-interface.md (sw/pump/venc_regs.h), the frame slot between the video half
// (docs/frontend-interface.md, all in this clock) and the sequencer (enc_seq.v, core
// clock), and this side of every crossing between the two clocks.
//
// Crossings:
//   - static configuration (RING_BASE, RING_SIZE, IN_BASE, REF_BASE, IDR_INTERVAL,
//     WD_LIMIT): plain registers here; the sequencer copies them while it handles the soft
//     reset, when the PS is waiting for STATUS[1] to fall. They take effect at the reset.
//   - NEXT (QP, FORCE_IDR request toggle) and RD_PTR: `nx_d`, through an enc_cdc_bus in
//     enc_top. FORCE_IDR reads back 1 until the sequencer has started an IDR after
//     the request (request / done toggles).
//   - frame slot: frm_* is accepted when the slot is free (enabled, not resetting); the
//     fields are held here and `x_f_req` toggles. The sequencer answers with `x_f_ack`
//     (equal to the request again) when it is done with the frame: rel_valid for its
//     buffer, and for a committed frame WR_PTR and the counters from `x_ev_*` / `x_wr_ptr`,
//     which are stable around the toggle.
//   - soft reset: four-phase `x_srst_req` / `x_srst_ack`; levels busy, ring wait, AXI
//     error; the index pointers as Gray codes; the index RAM is read here directly.
//
// fe_enable = (enable or a frame in the slot) and not resetting: it falls only when the
// encoder holds no input buffer, or at a soft reset (the video half then takes all buffers
// back). The first frame accepted after fe_enable was low is made an IDR.
`default_nettype none
module enc_regs #(
    parameter [15:0] VERSION   = 16'd2,
    parameter [31:0] RING_RST  = 32'h0B00_0000,
    parameter [31:0] SIZE_RST  = 32'h0100_0000,
    parameter [31:0] IN_RST    = 32'h0E00_0000,
    parameter [31:0] REF_RST   = 32'h0A80_0000
) (
    input  wire        aclk,
    input  wire        aresetn,
    // GP0 register slave (AXI3, 32-bit, single beats)
    input  wire [11:0] awid,   input  wire [31:0] awaddr, input  wire [3:0] awlen,
    input  wire        awvalid, output wire       awready,
    input  wire [31:0] wdata,  input  wire [3:0]  wstrb,  input  wire       wlast,
    input  wire        wvalid,  output wire       wready,
    output wire [11:0] bid,    output wire [1:0]  bresp,  output wire       bvalid,
    input  wire        bready,
    input  wire [11:0] arid,   input  wire [31:0] araddr, input  wire [3:0] arlen,
    input  wire        arvalid, output wire       arready,
    output wire [11:0] rid,    output wire [31:0] rdata,  output wire [1:0] rresp,
    output wire        rlast,  output wire        rvalid, input  wire       rready,
    output wire        irq,
    input  wire [32:0] pts_now,         // 90 kHz PTS in aclk
    input  wire [12:0] src_w,           // displayed size from the mode detector (slow levels,
    input  wire [11:0] src_h,           // any clock)
    // ---- video half (aclk)
    output reg         fe_enable = 1'b0,
    output reg  [31:0] fe_cfg,
    output wire [31:0] in_base,
    output wire [3:0]  axi_cache,
    output wire [2:0]  axi_prot,
    output reg         rel_valid = 1'b0,
    output wire [1:0]  rel_buf,
    input  wire        frm_valid,
    output wire        frm_ready,
    input  wire [1:0]  frm_buf,
    input  wire [32:0] frm_pts,
    input  wire [7:0]  frm_mbw,
    input  wire [7:0]  frm_mbh,
    input  wire [7:0]  frm_flags,
    input  wire        drop_pulse,
    input  wire [3:0]  fe_err,
    // ---- to the core clock
    output reg         x_srst_req = 1'b0,
    output reg         x_f_req = 1'b0,
    output reg  [1:0]  x_f_buf,
    output reg  [32:0] x_f_pts,
    output reg  [7:0]  x_f_mbw,
    output reg  [7:0]  x_f_mbh,
    output reg         x_f_idr,
    output reg  [7:0]  x_f_dropped,
    output wire [31:12] x_ring_base,
    output wire [31:0] x_ring_size,
    output wire [31:23] x_ref_base,
    output wire [31:12] x_in_base,
    output wire [15:0] x_idr_interval,
    output wire [23:0] x_wd_limit,
    output wire [5:0]  x_idx_rgray,
    output wire [35:0] nx_d,            // {rd_ptr[31:3], force request toggle, qp[5:0]}
    // ---- from the core clock
    input  wire        x_srst_ack,
    input  wire        x_f_ack,
    input  wire        x_ev_commit,
    input  wire        x_ev_err,
    input  wire        x_ev_axi,
    input  wire [31:0] x_wr_ptr,
    input  wire        x_busy,
    input  wire        x_ring_wait,
    input  wire        x_axi_sticky,
    input  wire        x_force_done,
    input  wire [5:0]  x_idx_wgray,
    // ---- index RAM read port (aclk)
    output wire [8:0]  ir_addr,
    input  wire [31:0] ir_data
);
    localparam [31:0] MAGIC = 32'h5645_4E43;     // "VENC"

    wire        r_wr, r_rd;
    wire [7:2]  r_waddr, r_raddr;
    wire [31:0] r_wdata;
    reg  [31:0] r_rdata;
    enc_regif #(.AB(8)) regif (.aclk(aclk), .aresetn(aresetn),
        .awid(awid), .awaddr(awaddr), .awlen(awlen), .awvalid(awvalid), .awready(awready),
        .s_wdata(wdata), .wvalid(wvalid), .wready(wready),
        .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
        .arid(arid), .araddr(araddr), .arlen(arlen), .arvalid(arvalid), .arready(arready),
        .rid(rid), .s_rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
        .wr(r_wr), .waddr(r_waddr), .wdata(r_wdata), .rd(r_rd), .raddr_live(r_raddr), .rdata(r_rdata));

    // ---------------------------------------------------------------- synchronisers
    wire        srst_ack, f_ack, busy_s, ring_wait_s, axi_sticky_s, force_done;
    wire [5:0]  wgray;
    enc_sync #(.W(6)) sy (.clk(aclk), .d({x_srst_ack, x_f_ack, x_busy, x_ring_wait, x_axi_sticky, x_force_done}),
        .q({srst_ack, f_ack, busy_s, ring_wait_s, axi_sticky_s, force_done}));
    enc_sync #(.W(6)) sg (.clk(aclk), .d(x_idx_wgray), .q(wgray));
    reg  [5:0]  wbin;
    integer     i;
    always @(*)
        for (i = 0; i < 6; i = i + 1)
            wbin[i] = ^(wgray >> i);

    // displayed size: two flops, then taken when two samples agree
    wire [24:0] sz_s;
    reg  [24:0] sz_q = 25'd0, sz = 25'd0;
    enc_sync #(.W(25)) ss (.clk(aclk), .d({src_h, src_w}), .q(sz_s));
    always @(posedge aclk) begin
        sz_q <= sz_s;
        if (sz_q == sz_s) sz <= sz_s;
    end

    // ---------------------------------------------------------------- registers
    reg         en, irq_en;
    reg  [3:0]  cache;
    reg  [2:0]  prot;
    reg  [31:12] ring_base, in_base_r;
    reg  [31:0] ring_size;
    reg  [31:23] ref_base;
    reg  [31:3] rd_ptr;
    reg  [5:0]  qp;
    reg         force_req;
    reg  [15:0] idr_interval;
    reg  [23:0] wd_limit;
    reg  [31:0] wr_ptr, c_frames, c_drop, c_aborts, c_axi;
    reg  [5:0]  rptr;
    reg         pts_hi;
    reg  [1:0]  rs;                      // soft reset: 0 idle, 1 request up, 2 request down
    wire        rst_busy = rs != 2'd0;
    reg         slot_idle, first_en;
    reg  [7:0]  pend_drop;
    reg  [7:0]  f_flags;

    assign x_ring_base    = ring_base;
    assign x_ring_size    = ring_size;
    assign x_ref_base     = ref_base;
    assign x_in_base      = in_base_r;
    assign x_idr_interval = idr_interval;
    assign x_wd_limit     = wd_limit;
    assign x_idx_rgray    = rptr ^ (rptr >> 1);
    assign nx_d           = {rd_ptr, force_req, qp};
    assign in_base        = {in_base_r, 12'd0};
    assign axi_cache      = cache;
    assign axi_prot       = prot;
    assign rel_buf        = x_f_buf;

    wire [5:0]  level   = wbin - rptr;
    wire        i_valid = level != 6'd0;
`ifdef ENC_BUG_REGS_POP
    wire        i_pop   = r_wr && r_waddr == 6'h15;     // broken variant (sim/enc/broken.py)
`else
    wire        i_pop   = r_wr && r_waddr == 6'h15 && i_valid;
`endif
    wire        active  = en && !rst_busy;
    assign irq       = irq_en && i_valid;
    assign frm_ready = slot_idle && active && fe_enable;
    wire        f_take = frm_valid && frm_ready;
    wire        f_fin  = !slot_idle && f_ack == x_f_req;

    always @(posedge aclk) begin
        rel_valid <= 1'b0;
        if (!aresetn) begin
            en <= 1'b0; irq_en <= 1'b0; cache <= 4'b0011; prot <= 3'b000;
            ring_base <= RING_RST[31:12]; ring_size <= SIZE_RST; in_base_r <= IN_RST[31:12];
            ref_base <= REF_RST[31:23]; qp <= 6'd26; force_req <= 1'b0;
            idr_interval <= 16'd10; wd_limit <= 24'd0; fe_cfg <= 32'd1;
            rptr <= 6'd0; rs <= 2'd0; x_srst_req <= 1'b0; x_f_req <= 1'b0;
            slot_idle <= 1'b1; first_en <= 1'b1; pend_drop <= 8'd0; fe_enable <= 1'b0;
            f_flags <= 8'd0; x_f_buf <= 2'd0; x_f_pts <= 33'd0; x_f_mbw <= 8'd0; x_f_mbh <= 8'd0;
            x_f_idr <= 1'b0; x_f_dropped <= 8'd0;
        end else begin
`ifdef ENC_BUG_FE_EN
            fe_enable <= en && !rst_busy;   // broken variant: disabled while holding a buffer
`else
            fe_enable <= (en || !slot_idle) && !rst_busy;
`endif
            if (!fe_enable) first_en <= 1'b1;
            if (i_pop) rptr <= rptr + 6'd1;

            // ---- frame slot
            if (drop_pulse) begin
                if (pend_drop != 8'hff) pend_drop <= pend_drop + 8'd1;
            end
            if (f_take) begin
                slot_idle <= 1'b0;
                x_f_req   <= ~x_f_req;
                x_f_buf   <= frm_buf;
                x_f_pts   <= frm_pts;
                x_f_mbw   <= frm_mbw;
                x_f_mbh   <= frm_mbh;
                x_f_idr   <= frm_flags[0] || first_en;
                f_flags   <= frm_flags;
                first_en  <= 1'b0;
                x_f_dropped <= frm_flags[0] ? pend_drop : 8'd0;
                if (frm_flags[0]) pend_drop <= {7'd0, drop_pulse};
            end
            if (f_fin) begin
                slot_idle <= 1'b1;
`ifdef ENC_BUG_REL
                rel_valid <= x_ev_commit;   // broken variant: no release of a skipped frame
`else
                rel_valid <= 1'b1;
`endif
            end

            // ---- soft reset
            case (rs)
                2'd1: if (srst_ack) begin
                    x_srst_req <= 1'b0;
                    rs <= 2'd2;
                    rptr <= 6'd0;
                    slot_idle <= 1'b1; rel_valid <= 1'b0; pend_drop <= 8'd0;
                end
                2'd2: if (!srst_ack) rs <= 2'd0;
                default: ;
            endcase

            // ---- writes
            if (r_wr) case (r_waddr)
                6'h02: begin                         // 0x08 CTRL
                    en     <= r_wdata[0];
                    irq_en <= r_wdata[1];
                    if (r_wdata[8] && rs == 2'd0) begin
                        rs <= 2'd1;
                        x_srst_req <= 1'b1;
                    end
                    cache  <= r_wdata[19:16];
                    prot   <= {r_wdata[22], 1'b0, r_wdata[20]};    // [1] = 0: secure
                end
                6'h04: ring_base <= r_wdata[31:12];  // 0x10
                6'h05: ring_size <= r_wdata;         // 0x14
                // 0x18 RD_PTR: below
                6'h08: begin                         // 0x20 NEXT
                    qp <= r_wdata[5:0];
                    if (r_wdata[8] && force_req == force_done) force_req <= ~force_req;
                end
                6'h09: idr_interval <= r_wdata[15:0];    // 0x24
                6'h0B: wd_limit  <= r_wdata[23:0];   // 0x2C
                6'h1D: in_base_r <= r_wdata[31:12];  // 0x74
                6'h1E: ref_base  <= r_wdata[31:23];  // 0x78
                6'h1F: fe_cfg    <= r_wdata;         // 0x7C
                default: ;
            endcase
        end
    end

    // ---- pointers and counters: one synchronous clear (hard reset or the soft reset's
    // clearing step) each, so that it maps onto the flip-flops' reset pins
    wire c_clr  = !aresetn || (rs == 2'd1 && srst_ack);
    wire commit = f_fin && x_ev_commit;
    always @(posedge aclk) begin
        if (c_clr) rd_ptr <= 29'd0;
        else if (r_wr && r_waddr == 6'h06 && rs == 2'd0) rd_ptr <= r_wdata[31:3];
        if (c_clr) wr_ptr <= 32'd0;
        else if (commit) wr_ptr <= x_wr_ptr;
        if (c_clr) c_frames <= 32'd0;
        else if (commit) c_frames <= c_frames + 32'd1;
        if (c_clr) c_aborts <= 32'd0;
        else if (commit && x_ev_err) c_aborts <= c_aborts + 32'd1;
        if (c_clr) c_axi <= 32'd0;
        else if (commit && x_ev_axi) c_axi <= c_axi + 32'd1;
        if (c_clr) c_drop <= 32'd0;
        else if (drop_pulse) c_drop <= c_drop + 32'd1;
    end

    // ---------------------------------------------------------------- reads
    // index words: entry word k is stored at RAM address {entry, (k + 12) mod 16}, which is
    // the register index's low four bits (0x30 -> 12 ... 0x3C -> 15, 0x40 -> 0 ... 0x50 -> 4)
    assign ir_addr = {rptr[4:0], r_raddr[5:2]};
    reg  [7:2]  ra;
    reg         rd_q = 1'b0;
    always @(posedge aclk) begin
        rd_q <= r_rd;
        if (r_rd) ra <= r_raddr;
        if (rd_q && ra == 6'h1B) pts_hi <= pts_now[32];        // 0x6C PTS_LO latches bit 32
    end
    wire [31:0] fill = wr_ptr - {rd_ptr, 3'd0};
    wire        is_idx = ra >= 6'h0C && ra <= 6'h14;
    always @(*) begin
        case (ra)
            6'h00: r_rdata = MAGIC;
            6'h01: r_rdata = {8'd0, 8'd5, VERSION};
            6'h02: r_rdata = {9'd0, prot, cache, 7'd0, rst_busy, 6'd0, irq_en, en};
            6'h03: r_rdata = {10'd0, level, 10'd0, ring_wait_s, busy_s, irq, axi_sticky_s, rst_busy, active};
            6'h04: r_rdata = {ring_base, 12'd0};
            6'h05: r_rdata = ring_size;
            6'h06: r_rdata = {rd_ptr, 3'd0};
            6'h07: r_rdata = wr_ptr;
            6'h08: r_rdata = {23'd0, force_req != force_done, 2'd0, qp};
            6'h09: r_rdata = {16'd0, idr_interval};
            6'h0A: r_rdata = {4'd0, sz[24:13], 3'd0, sz[12:0]};
            6'h0B: r_rdata = {8'd0, wd_limit};
            6'h16: r_rdata = c_frames;
            6'h17: r_rdata = c_drop;
            6'h18: r_rdata = c_aborts;
            6'h19: r_rdata = c_axi;
            6'h1A: r_rdata = fill;
            6'h1B: r_rdata = pts_now[31:0];
            6'h1C: r_rdata = {31'd0, pts_hi};
            6'h1D: r_rdata = {in_base_r, 12'd0};
            6'h1E: r_rdata = {ref_base, 23'd0};
            6'h1F: r_rdata = fe_cfg;
            6'h20: r_rdata = {f_flags, x_f_mbh, x_f_mbw, 3'd0, slot_idle, fe_err};
            default: r_rdata = 32'd0;
        endcase
        if (is_idx)
            r_rdata = !i_valid ? 32'd0 : ra == 6'h10 ? {1'b1, ir_data[30:0]} : ir_data;
    end
endmodule
`default_nettype wire
