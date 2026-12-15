   // ------------------------------------------------------------- the trace store
   // Stage 1 of docs/PLAN-2026-12-08-trace-cache.md, "Integration": ts_store, ts_fill and ts_pred take
   // the place of the fetch ring, fetch and the stream predictor. The store's rows, four instructions
   // at a time, are the bundles that enter the fetch register; everything from there on is unchanged.
   // Included in smolrv64_frontend's body.
   localparam integer TVW = 38, TUW = 46, TSB = 13, TCW = 12;
   localparam [2:0]   TK_BR = 3'd1;
   localparam [31:0]  TS_IRQ = 32'h7F00_0073;              // fetch's interrupt pseudo-op (src/fetch.v)
   initial if (PCW != TVW + 2 || FW < 4 || DCR_HIT != 2)
      $fatal(1, "smolrv64_frontend (the trace store): PCW=%0d FW=%0d DCR_HIT=%0d: the store needs PCW = 40, FW >= 4 and the hit bit at 2",
             PCW, FW, DCR_HIT);
   function automatic [PCW-1:0] ts_pc(input [TVW-1:0] h);  // a halfword address as a PC
      ts_pc = {h[TVW-1], h, 1'b0};
   endfunction

   // THE RESTART. A redirect restarts the store at its target. A freeze (fence.i, an I$ invalidation,
   // a mapping or regime change) holds it restarting at the next instruction not yet handed over
   // (ts_npc), so its last cycle's lookup has the new context, and withholds the store's bundles. The
   // fill dies with either. Reset restarts at RESET_PC a cycle later.
   reg  [TVW-1:0] ts_npc;
   reg            ts_rst_q;
   // A NON-CANONICAL TARGET (PCW's top bit is not bit 38's sign) can only fault: the store, which keys
   // by VA[38:1], is held empty while the iMMU sees that PC, and its fault is the fault op.
   reg            ts_nc;
   reg  [PCW-1:0] ts_ncpc;
   always @(posedge clk)
      if (reset) ts_nc <= 1'b0;
      else if (redirect) begin ts_nc <= redirect_pc[PCW-1] != redirect_pc[PCW-2]; ts_ncpc <= redirect_pc; end
   wire           ts_kill = redirect | imem_freeze | ts_nc;
   wire [TVW-1:0] ts_ra   = redirect ? redirect_pc[TVW:1] : ts_npc;
   // THE EPOCH. fence.i and a TLB flush (sfence.vma, a satp write) empty the store by changing the key;
   // a regime change alone does not (privilege is in the key). When the epoch wraps, the store clears
   // its tags.
   // An sfence.vma of one address changes only the mapping that covers it, so it moves the epoch
   // only if the fill translated in that mapping since the epoch last moved. THE CODE FILTER has a
   // bit per hashed region the fill translated in, at its leaf's size (64 KiB at level 0, which a
   // NAPOT page is, 2 MiB, 1 GiB), set as a chunk request goes out and cleared as the epoch moves; the
   // sfence's address is looked up at all three sizes.
   reg  [7:0]     ts_ep;
   reg            ts_fl_q;
   reg  [255:0]   ts_cf;
   function [7:0] cf_h(input [1:0] lv, input [38:12] va);
      reg [26:0] r;
      begin
         r    = lv == 2'd0 ? {4'd0, va[38:16]} : lv == 2'd1 ? {9'd0, va[38:21]} : {18'd0, va[38:30]};
         cf_h = r[7:0] ^ r[15:8] ^ r[23:16] ^ {5'd0, r[26:24]} ^ {lv, 6'd0};
      end
   endfunction
   wire [7:0]     cf_s0 = cf_h(2'd0, ts_fva), cf_s1 = cf_h(2'd1, ts_fva), cf_s2 = cf_h(2'd2, ts_fva);
   wire           ts_cfh  = ts_cf[cf_s0] | ts_cf[cf_s1] | ts_cf[cf_s2];
   wire           ts_fle  = ts_flush & ~(ts_fpg & ~ts_cfh);
   wire           ts_bump = ts_fle & ~ts_fl_q;
   always @(posedge clk) begin
      ts_rst_q <= reset;
      ts_fl_q  <= ts_fle & ~reset;
      if (reset) ts_ep <= 8'd0; else if (ts_bump) ts_ep <= ts_ep + 8'd1;
   end
   wire [TCW-1:0] ts_ctx = {ts_ep, priv, fs_off, vs_off};

   wire [10:0]       s_pfh;                              // a row's followed transfers, for the history
   wire [2:0]        s_pfk;
   wire              s_ar, s_undo, s_miss, s_uv, s_ul, s_utk, s_inv, s_take, p_tk, f_tk, f_in, f_fo;
   wire [2:0]        s_kind;
   wire [TVW-1:0]    s_plast, s_fall, s_ma, s_ua, s_utgt, p_tgt, f_ba, f_xa, f_fa;
   wire              f_xv;
   wire [PDW-1:0]    p_pdet, s_upd;
   wire [RASB-1:0]   p_rsp;
   wire [RASB+GHL-1:0] p_pre;
   wire [4*11-1:0]   s_ughr;                             // each delivered uop's history before it
   wire [4*TUW-1:0]  s_uops;
   wire [1:0]        s_un1;
   wire [TSB:0]      s_urow, s_invr;
   wire              f_fw, f_creq, f_fault, f_fhi;
   wire              ts_err;                               // the store's delivered-address check
   wire              ts_fault = f_fault | ts_nc;           // the fault op: the fill's, or the target's
   wire              ts_fhi   = f_fhi & ~ts_nc;
   wire [8*TUW+4+2*TVW-1:0] f_fd;
   wire [TVW-4:0]    f_ca;
   ts_store #(.RL(3), .SB(TSB), .VW(TVW), .CW(TCW), .UW(TUW), .PDW(PDW), .RASB(RASB)) u_ts
     (.clk(clk), .reset(reset), .ctx(ts_ctx), .scrub(ts_bump & (ts_ep == 8'hFF)),
      .redir(ts_kill | ts_rst_q), .redir_a(ts_ra), .redir_link(1'b0),
      .p_last(s_plast), .p_fh(s_pfh), .p_fk(s_pfk), .ar_v(s_ar), .a_kind(s_kind), .a_fall(s_fall), .a_tk(p_tk), .a_tgt(p_tgt),
      .a_pdet(p_pdet), .a_ghr(p_pre[GHL-1:0]), .undo(s_undo), .ras_sp(p_rsp), .inv_v(s_inv), .inv_row(s_invr),
      .miss(s_miss), .miss_a(s_ma), .fw_en(f_fw), .fw_data(f_fd),
      .u_v(s_uv), .u_uops(s_uops), .u_n1(s_un1), .u_first(), .u_last(s_ul), .u_a(s_ua), .u_row(s_urow),
      .u_tk(s_utk), .u_tgt(s_utgt), .u_pdet(s_upd), .u_ghr(s_ughr), .u_take(s_take), .err(ts_err));
// The trace's shape, tunable: whether a branch the counters predict strongly taken is followed (FB)
// and whether a jump that is not a call is (FJ)
`ifndef SMOLRV64_TS_FB
 `define SMOLRV64_TS_FB 1         // strongly-taken branches are followed
`endif
`ifndef SMOLRV64_TS_FJ
 `define SMOLRV64_TS_FJ 1         // jumps are followed; calls always end a trace
`endif
   ts_pred #(.VW(TVW), .PCW(PCW), .GHL(GHL), .RASB(RASB), .PDW(PDW), .RB(TSB + 1), .FB(`SMOLRV64_TS_FB)) u_tp
     (.clk(clk), .reset(reset), .p_last(s_plast), .p_fh(s_pfh), .p_fk(s_pfk), .a_v(s_ar), .a_kind(s_kind), .a_fall(s_fall),
      .a_tk(p_tk), .a_tgt(p_tgt), .a_pdet(p_pdet), .a_pre(p_pre), .rsp_nx(p_rsp), .undo(s_undo),
      .rollback(redirect), .rb_rsp(redirect_rsp), .rb_ghr(redirect_ghr), .f_a(f_ba), .f_tk(f_tk), .f_in(f_in), .f_fo(f_fo),
      .res_v(res_v), .res_cbr(res_cbr), .res_ret(res_ret), .res_taken(res_taken), .res_pdet(res_pdet),
      .res_tgt(res_tgt), .res_last(res_last), .inv_v(s_inv), .inv_row(s_invr));
   ts_fill #(.VW(TVW), .UW(TUW), .PCW(PCW), .SEQW(SEQW), .PDW(PDW), .FJ(`SMOLRV64_TS_FJ)) u_tf
     (.clk(clk), .reset(reset), .fs_off(fs_off), .vs_off(vs_off), .start(s_miss & ~ts_kill), .start_a(s_ma),
      .kill(ts_kill), .x_a(f_xa), .x_v(f_xv), .x_ok(imem_xlate_ok), .x_fault(imem_fault), .c_req(f_creq), .c_a(f_ca),
      .c_ack(ic_ack), .c_v(ic_valid), .c_data(ic_data), .br_a(f_ba), .br_taken(f_tk), .br_in(f_in), .br_fo(f_fo),
      .fw_en(f_fw), .fw_data(f_fd), .fault(f_fault), .fault_hi(f_fhi), .fault_a(f_fa));

   // ---- the fill's translation and chunks: the iMMU translates x_a, the I$ reads the chunk in its page ----
   wire [38:0]    f_cva = {f_ca, 4'd0};
   // the code filter's mark goes in a cycle after its request (a register between the iMMU's
   // answer and the filter): an sfence.vma that follows kills the fill before it writes the row
   reg            cf_v;
   reg  [7:0]     cf_f;
   always @(posedge clk) begin
      cf_v <= f_creq && !reset;
      cf_f <= cf_h(imem_xlvl, f_xa[TVW-1:11]);
      if (reset || ts_bump) ts_cf <= 256'd0;
      else if (cf_v) ts_cf[cf_f] <= 1'b1;
   end
   assign imem_addr  = ts_nc ? ts_ncpc : ts_pc(f_xa);
   assign imem_xreq  = f_xv;
   assign imem_ipc   = ts_nc ? ts_ncpc : ts_pc(f_fa);
   assign imem_flush = reset | redirect | imem_freeze;
   assign ic_req     = f_creq & ~imem_freeze;
   assign ic_va      = {25'd0, f_cva};
   assign ic_pa      = {{(64-PCW){1'b0}}, (imem_xlvl != 2'd0) ? {imem_pa[PCW-1:21], f_cva[20:0]} : {imem_pa[PCW-1:12], f_cva[11:0]}};
   assign ic_tag     = {`SMOLRV64_ICTAG_W{1'b0}};
   assign fe_avail   = {$clog2(HW+2){1'b0}};               // the counters' window: none (FE_IC takes the bubbles)
   assign fe_ok      = 1'b0;
   assign cur_seq    = {SEQW{1'b0}};

   // ---- the bundle: the head row's uops 0-3, then 4-7 ----
   // A slot's PC is the trace's page and the uop's offset. Its details: the row's prediction for the
   // row's last instruction; a branch inside the trace carries its row (ts_pred), with ctr 0 (not
   // taken, inside) or 3 (taken, followed); any other, the details of an unpredicted instruction. All
   // have the row's rsp before them, and their own path history: the row's, with the row's followed
   // transfers before them folded in. A followed transfer (its uop ends a bundle, and it is not
   // the row's last) is predicted taken to the next uop: the next slot's PC, or, in slot 3, uop 4's
   // as the bundle's target (u_tk, u_tgt).
   wire [4*PCW-1:0] ts_pcs;
   wire [4*PDW-1:0] ts_pds;
   wire [4*32-1:0]  ts_ins;
   wire [3:0]       ts_sv;
   wire [FW-1:0]    ts_fo;                               // a followed transfer...
   wire [FW*PCW-1:0] ts_otg;                             // ...and each slot's target
   genvar tg;
   generate for (tg = 0; tg < 4; tg = tg + 1) begin: tsl
      wire [TUW-1:0] u  = s_uops[tg*TUW +: TUW];
      wire [2:0]     kd = u[45:43];
      wire           rl = s_ul && (tg == s_un1);
      wire           fo = u[42] && !rl;
      wire [RASB+GHL-1:0] pre = {s_upd[PDW-1 -: RASB], s_ughr[tg*11 +: GHL]};
      assign ts_sv[tg] = tg <= s_un1;
      assign ts_fo[tg] = fo;
      assign ts_otg[tg*PCW +: PCW] = tg == 3 || tg == s_un1 ? bp_tgt : ts_pcs[(tg == 3 ? tg : tg + 1)*PCW +: PCW];
      assign ts_ins[tg*32 +: 32]   = u[30] ? {16'd0, u[15:0]} : {u[29:0], 2'b11};
      assign ts_pcs[tg*PCW +: PCW] = ts_pc({s_ua[TVW-1:11], u[41:31]});
      assign ts_pds[tg*PDW +: PDW] = rl ? s_upd : kd == TK_BR ? {pre, 1'b0, s_urow, 1'b0, {2{fo}}}
                                   : {pre, 1'b0, 2'b01, {(PDW-RASB-GHL-7){1'b0}}, 1'b0, 1'b0, 2'b01};
   end endgenerate
   // where the stream goes after the bundle: the row's successor, or the instruction after its last slot
   wire [TUW-1:0]   ts_lu  = s_uops[s_un1*TUW +: TUW];
   wire [TVW-1:0]   ts_lh  = {s_ua[TVW-1:11], ts_lu[41:31]};
   wire [TVW-1:0]   ts_nxt = s_utk ? s_utgt : ts_lh + (ts_lu[30] ? {{(TVW-1){1'b0}}, 1'b1} : {{(TVW-2){1'b0}}, 2'd2});
   wire [FW*PDW-1:0] ts_pd;
   reg  [FW-1:0]    ts_dsv;
   reg  [FW*32-1:0] ts_dins;
   reg  [FW*PCW-1:0] ts_dpc;
   reg  [FW*PDW-1:0] ts_dpd;
   integer          tk2;
   always @* begin
      ts_dsv = {FW{1'b0}};  ts_dins = {FW*32{1'b0}};  ts_dpc = {FW*PCW{1'b0}};  ts_dpd = {FW*PDW{1'b0}};
      for (tk2 = 0; tk2 < 4; tk2 = tk2 + 1) begin
         ts_dsv[tk2] = ts_sv[tk2];
         ts_dins[tk2*32 +: 32]   = ts_ins[tk2*32 +: 32];
         ts_dpc[tk2*PCW +: PCW]  = ts_pcs[tk2*PCW +: PCW];
         ts_dpd[tk2*PDW +: PDW]  = ts_pds[tk2*PDW +: PDW];
      end
      if (irq_pres) begin                                  // the interrupt pseudo-op, at slot 0's PC
         ts_dsv = {{(FW-1){1'b0}}, 1'b1};
         ts_dins[31:0] = TS_IRQ;
      end
   end
   assign irq_pres = irq_inject & s_uv & ~imem_freeze;
   assign dq_valid = s_uv & ~imem_freeze;
   assign dq_sv    = ts_dsv;
   assign dq_inst  = ts_dins;
   assign dq_pc    = ts_dpc;
   assign ts_pd    = ts_dpd;
   assign dq_seq   = {FW*SEQW{1'b0}};
   assign dq_pk    = irq_pres ? 2'd2 : s_utk ? 2'd1 : 2'd0;
   assign bp_tgt   = ts_pc(s_utgt);
   assign s_take   = fire & ~irq_pres;
   always @(posedge clk)
      if (reset)         ts_npc <= RESET_PC[TVW:1];
      else if (redirect) ts_npc <= redirect_pc[TVW:1];
      else if (s_take)   ts_npc <= ts_nxt;
