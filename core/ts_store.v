`default_nettype none
// ts_store: the trace store's read side, fill write and delivery (docs/PLAN-2026-12-08-trace-cache.md,
// "The POR's store in RTL" and "Integration"). 2-way set-associative blocks of eight uops, one block
// per URAM row, tags read in sequence with the rows.
//
// A trace is keyed by its start address A (VA[38:1], halfwords) and the context ctx (the epoch,
// privilege, FS and VS off). Set = A[SB-1:0] ^ A[2SB-1:SB], tag = A[VW-1:SB]: the pair gives A back,
// so a tag hit is exact. Its row is {set, way}.
//
// A row (576 bits): NU uops of UW bits, then n-1 (3), a spare bit, the taken successor's A (VW: a
// branch's or a JAL's target), and the row's own A (VW). A uop is {gc, kind, last, page offset, RVC,
// the instruction}; the not-taken successor is the last instruction's fall-through.
//
//   issue    cur, the next row, goes to the URAM; block RAMs whose address register IS cur's D input
//            name the row after it, one cycle later. That is the next-row loop, and it predicts the
//            way too: pred[ph(row, its predecessor)] is the row's last successor on that path (the
//            path stands in for the history ts_pred's choice depends on), but a return row's is the row stack's
//            top. A row's end (rk: a call, a return or other, written by the fill) says which; a
//            call row pushes the row after its return (rret[call row]) on the row stack, whose
//            pointer is ts_pred's return stack's whenever the stream restarts.
//   P        a row's data RL cycles after its issue. Its last instruction's address goes to the row
//            predictor (ts_pred), which reads its tables.
//   arrive   a cycle later the predictor's answer picks the row's successor (the taken target, the
//            fall-through, or a predicted jalr target), and a tag lookup of it starts.
//   confirm  a cycle after it arrives, the row is checked against the lookup its predecessor started:
//            the same row, or a restart at the lookup's row (training pred[predecessor]) or a miss.
//            The first row after a restart came from a lookup and needs no check. A row that fails
//            undoes its prediction (undo).
//   deliver  confirmed rows wait in an FD-deep FIFO with their prediction; dispatch takes uops 0-3,
//            then 4-7 of a row.
//
// A redirect squashes everything and looks its address up. A miss stops the store and reports the
// address; the fill builds the row and writes it (fw_en), and the store restarts at that row.
// scrub clears every tag (the epoch wrapped); a redirect meanwhile waits for it.
module ts_store #(
   parameter integer RL  = 3,      // URAM read latency, address register included
   parameter integer SB  = 13,     // set bits: 8 K sets x 2 ways = 16 K rows
   parameter integer VW  = 38,     // a trace's start address: VA[38:1]
   parameter integer CW  = 12,     // context: the epoch, privilege, FS and VS off
   parameter integer UW  = 62,     // uop bits
   parameter integer NU  = 8,      // uops per row
   parameter integer FD  = 8,      // delivery FIFO rows
   parameter integer PDW = 32,     // the row predictor's details
   parameter integer RASB = 3      // the row stack: as deep as ts_pred's return stack
) (
   input  wire               clk,
   input  wire               reset,
   input  wire [CW-1:0]      ctx,
   input  wire               scrub,
   // a redirect: the address whose trace to fetch
   input  wire               redir,
   input  wire [VW-1:0]      redir_a,
   input  wire               redir_link,    // redir_a is the successor of the row just filled
   // the row predictor (ts_pred)
   output wire [VW-1:0]      p_last,        // P: the next row's last instruction's last halfword
   output wire               ar_v,          // a row arrives and stands
   output reg  [2:0]         a_kind,        // ...its last instruction's kind
   output reg  [VW-1:0]      a_fall,        // ...and fall-through
   input  wire               a_tk,
   input  wire [VW-1:0]      a_tgt,
   input  wire [PDW-1:0]     a_pdet,
   output wire               undo,          // the row that arrived last cycle did not stand
   input  wire [RASB-1:0]    ras_sp,        // ts_pred's return stack pointer, next cycle
   input  wire               inv_v,         // drop the trace in this row
   input  wire [SB:0]        inv_row,
   // a miss: the store waits for the fill or a redirect
   output reg                miss,
   output reg  [VW-1:0]      miss_a,
   // fill: the row for the last miss
   input  wire               fw_en,
   input  wire [575:0]       fw_data,
   // delivery, a bundle at a time: up to four uops, ending at the trace's last or at one whose end
   // bit is set (a followed taken transfer: its target is the next uop)
   output wire               u_v,
   output wire [4*UW-1:0]    u_uops,
   output wire [1:0]         u_n1,          // uops valid - 1
   output wire               u_first,       // the trace's first bundle
   output wire               u_last,        // ...its last
   output wire [VW-1:0]      u_a,           // the trace's start address
   output wire [SB:0]        u_row,         // ...its row
   output wire               u_tk,          // the bundle's last instruction is predicted to leave the sequence...
   output wire [VW-1:0]      u_tgt,         // ...to here
   output wire [PDW-1:0]     u_pdet,        // the trace's last instruction's details
   input  wire               u_take
);
   localparam integer TG = VW - SB;                       // tag bits
   localparam integer RB = SB + 1;                        // row bits: {set, way}
   localparam integer EW = 1 + CW + TG;                   // a tag entry: {valid, ctx, tag}
   localparam integer UB = NU * UW;                       // 496
   localparam integer DW = RB + VW + 1 + VW + PDW + 3 + UB;   // a FIFO entry: {row, A, tk, tgt, pdet, n-1, uops}
   localparam integer FB = $clog2(FD);
   localparam integer RS = RL + 1;                        // issue to arrival
   localparam [2:0]   K_NONE = 3'd0, K_BR = 3'd1, K_JAL = 3'd2, K_CALLD = 3'd3, K_CALLI = 3'd5, K_RET = 3'd6;
   localparam [1:0]   C_OTH = 2'd0, C_CALL = 2'd2, C_RET = 2'd3;   // a row's end, for the loop
   function [1:0] cls(input [2:0] kd);
      cls = kd == K_CALLD || kd == K_CALLI ? C_CALL : kd == K_RET ? C_RET : C_OTH;
   endfunction
   initial if (UB + 4 + 2 * VW != 576) $fatal(1, "ts_store: a row is %0d bits, not 576", UB + 4 + 2 * VW);

   /* verilator lint_off UNUSEDSIGNAL */   // the set is the low 2*SB bits folded; the tag holds all of them
   function [SB-1:0] set_of(input [VW-1:0] a); set_of = a[SB-1:0] ^ a[2*SB-1:SB]; endfunction
   /* verilator lint_on UNUSEDSIGNAL */

   // ---- the row's fields: at P (the URAM's data) and at arrival (q) ----
   wire [575:0]  qp_d;                                    // the URAM's data, RL cycles after the issue
   wire [2:0]    p_n1  = qp_d[UB+2:UB];
   wire [VW-1:0] p_a   = qp_d[UB+4+VW +: VW];
   wire [UW-1:0] p_lu  = qp_d[p_n1 * UW +: UW];           // the last uop
   wire [10:0]   p_off = p_lu[41:31];
   wire          p_rvc = p_lu[30];
   wire [VW-1:0] p_ins = {p_a[VW-1:11], p_off};           // the last instruction's first halfword
   assign p_last = p_ins + {{(VW-1){1'b0}}, !p_rvc};
   reg  [575:0]  q;
   wire [2:0]    q_n1  = q[UB+2:UB];
   wire [VW-1:0] q_at  = q[UB+4 +: VW];
   wire [VW-1:0] q_a   = q[UB+4+VW +: VW];

   // ---- issue state ----
   reg  [RB-1:0] cur;                                     // the next row to issue
   reg           cv, cur_head;
   reg  [RB:0]   nx;                                      // pred[cur]: {valid, row}

   // ---- in flight: issued rows, RS stages ----
   reg  [RS-1:0] sv;                                      // a row in flight
   reg  [RS-1:0] sh;                                      // it is the first row after a restart
   reg  [RB-1:0] sp [0:RS-1];                             // its row
   reg  [RB-1:0] spp [0:RS-1];                            // ...and its predecessor
   reg  [RB:0]   sc [0:RS-1];                             // a return row: the call row it popped
   wire          squash;                                  // a confirm failed: every younger row dies
   reg           scr;                                     // scrubbing
   assign ar_v   = sv[RS-1] && !squash && !redir && !scr;

   // ---- the arriving row's successor and prediction ----
   wire [VW-1:0] succ = a_kind == K_BR ? (a_tk ? q_at : a_fall)
                      : a_kind == K_JAL || a_kind == K_CALLD ? q_at
                      : a_kind == K_NONE ? a_fall : a_tgt;

   // ---- the tag lookup: L0 request, L1 tag RAMs read, then ex ----
   wire [VW-1:0] l0_a   = redir ? redir_a : succ;
   reg           l1_v, l1_train;
   reg  [VW-1:0] l1_a;
   reg  [RB-1:0] l1_prev, l1_pp;                          // the predecessor, and its own
   reg  [1:0]    l1_pk;                                   // the predecessor's end
   reg  [RB:0]   l1_call;                                 // a return row's call row (from the row stack)
   reg  [RB-1:0] last_fill, last_pp;                      // the last filled row and its predecessor
   (* ram_style = "block" *) reg [EW-1:0] tag0 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg [EW-1:0] tag1 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg          lru  [0:(1 << SB) - 1];   // the way to replace
   reg  [EW-1:0] e0, e1;
   reg           e_lru;
   integer z;
   initial for (z = 0; z < (1 << SB); z = z + 1) begin tag0[z] = {EW{1'b0}}; tag1[z] = {EW{1'b0}}; lru[z] = 1'b0; end
   always @(posedge clk) begin
      e0    <= tag0[set_of(l0_a)];
      e1    <= tag1[set_of(l0_a)];
      e_lru <= lru[set_of(l0_a)];
   end
   wire [EW-1:0] key = {1'b1, ctx, l1_a[VW-1:SB]};
   wire          h0  = e0 == key;
   wire          h1  = e1 == key;
   wire          vic = !e0[EW-1] ? 1'b0 : !e1[EW-1] ? 1'b1 : e_lru;

   // ex: the lookup's answer, waiting for the row it confirms (or for nothing to be in flight)
   reg           ex_v, ex_hit, ex_train, ex_vic;
   reg  [VW-1:0] ex_a;
   reg  [RB-1:0] ex_row, ex_prev, ex_pp;
   reg  [1:0]    ex_pk;
   reg  [RB:0]   ex_call;

   // ---- confirm: the arrived row, a cycle later ----
   reg           qd_v, qd_head;
   reg  [RB-1:0] qd_row;
   reg  [DW-RB-1:0] qd_e;                                 // its FIFO entry but the row
   wire          qd_ok  = qd_head || (ex_v && ex_hit && ex_row == qd_row);
   assign squash        = qd_v && !qd_ok;
   assign undo          = squash;
   wire          push   = qd_v && qd_ok;
   wire          idle   = sv == 0 && !qd_v && !cv;        // nothing issued or waiting to be
   wire          ex_act = ex_v && (squash || idle) && !redir;           // no row matched: act on ex
   wire          use_ex = ex_v && (squash || idle || (push && !qd_head));
   wire          restart = ex_act && ex_hit;
   wire          frs     = fw_en && !redir;               // the filled row: restart at it, trained
   wire          lk_miss = ex_act && !ex_hit;

   // the fill's row and its tag
   reg           mp;                                      // a miss waits for its fill
   reg  [SB-1:0] mp_set;
   reg  [EW-1:0] mp_key;
   reg           mp_way, mp_train;
   reg  [RB-1:0] mp_prev, mp_pp;
   reg  [1:0]    mp_pk;
   reg  [RB:0]   mp_call;
   wire [RB-1:0] fw_row = {mp_set, mp_way};

   wire [2:0]    fw_n1 = fw_data[UB+2:UB];                // the filled row's last uop
   wire [UW-1:0] fw_lu = fw_data[fw_n1 * UW +: UW];

   // ---- issue ----
   (* ram_style = "block" *) reg [RB:0] pred  [0:(1 << RB) - 1];   // {valid, row}: the last successor on the path
   function automatic [RB-1:0] ph(input [RB-1:0] r, input [RB-1:0] p);   // a row and its predecessor
      ph = r ^ {p[RB-4:0], p[RB-1:RB-3]};
   endfunction
   (* ram_style = "block" *) reg [RB:0] rret  [0:(1 << RB) - 1];   // a call row: the row after its return
   (* ram_style = "block" *) reg [1:0]  rk    [0:(1 << RB) - 1];   // a row's end (C_*)
   initial for (z = 0; z < (1 << RB); z = z + 1) begin
      pred[z] = {(RB+1){1'b0}}; rret[z] = {(RB+1){1'b0}}; rk[z] = C_OTH;
   end
   localparam integer NR = 1 << RASB;
   reg  [RB:0]   rs_ret  [0:NR-1];                        // the row stack: the row after the return...
   reg  [RB-1:0] rs_call [0:NR-1];                        // ...and the call row that pushed it
   reg  [RASB-1:0] rsp;
   reg  [RB:0]   rrq;
   reg  [1:0]    ck;
   wire          rs_hit = ck == C_RET && rs_ret[rsp][RB];
   wire [RB:0]   nsel   = rs_hit ? rs_ret[rsp] : nx;
   reg  [FB:0]   f_cnt;
   integer       k, inflight;
   always @* begin
      inflight = 0;
      for (k = 0; k < RS; k = k + 1) inflight = inflight + {31'd0, sv[k]};
   end
   wire          credit = {{(31-FB){1'b0}}, f_cnt} + inflight + {31'd0, qd_v} < FD;
   wire          iss    = cv && credit && !squash && !redir;
   wire [RB-1:0] cur_d  = frs ? fw_row : restart ? ex_row : iss ? nsel[RB-1:0] : cur;
   reg  [RB-1:0] prv;                                     // cur's predecessor
   wire [RB-1:0] prv_d  = frs ? mp_prev : restart ? ex_prev : iss ? cur : prv;
   wire          cv_d   = frs || restart || (cv && !squash && !redir && !(iss && !nsel[RB]));
   always @(posedge clk) begin
      nx       <= pred[ph(cur_d, prv_d)];
      prv      <= prv_d;
      rrq      <= rret[cur_d];
      ck       <= frs ? cls(fw_lu[45:43]) : rk[cur_d];    // the filled row's end, as it is written
      if (frs || restart) rsp <= ras_sp;
      else if (iss && ck == C_CALL) begin
         rs_ret[rsp + 1'b1] <= rrq;  rs_call[rsp + 1'b1] <= cur;  rsp <= rsp + 1'b1;
      end else if (iss && ck == C_RET) rsp <= rsp - 1'b1;
      cur      <= cur_d;
      cv       <= !reset && !scr && cv_d;
      cur_head <= frs || restart || (cur_head && !iss);
   end

   // ---- the rows: RL cycles from the issue to P, one more to arrival ----
   reg  [RB-1:0] raddr;
   integer i;
   always @(posedge clk) begin
      raddr <= cur;
      sv    <= reset || squash || redir || scr ? {RS{1'b0}} : {sv[RS-2:0], iss};
      sh    <= {sh[RS-2:0], cur_head};
      sp[0] <= cur;  spp[0] <= prv;
      sc[0] <= {ck == C_RET, rs_call[rsp]};
      for (i = 1; i < RS; i = i + 1) begin sp[i] <= sp[i-1]; spp[i] <= spp[i-1]; sc[i] <= sc[i-1]; end
      q      <= qp_d;
      a_kind <= p_lu[45:43];
      a_fall <= p_last + 1'b1;
   end

`ifdef SYNTHESIS
   xpm_memory_sdpram #(
      .ADDR_WIDTH_A        ( RB ),
      .ADDR_WIDTH_B        ( RB ),
      .AUTO_SLEEP_TIME     ( 0 ),
      .BYTE_WRITE_WIDTH_A  ( 576 ),
      .CASCADE_HEIGHT      ( 4 ),
      .CLOCKING_MODE       ( "common_clock" ),
      .ECC_MODE            ( "no_ecc" ),
      .MEMORY_INIT_FILE    ( "none" ),
      .MEMORY_INIT_PARAM   ( "" ),
      .MEMORY_OPTIMIZATION ( "true" ),
      .MEMORY_PRIMITIVE    ( "ultra" ),
      .MEMORY_SIZE         ( 576 * (1 << RB) ),
      .MESSAGE_CONTROL     ( 0 ),
      .READ_DATA_WIDTH_B   ( 576 ),
      .READ_LATENCY_B      ( RL - 1 ),
      .READ_RESET_VALUE_B  ( "0" ),
      .RST_MODE_A          ( "SYNC" ),
      .RST_MODE_B          ( "SYNC" ),
      .SIM_ASSERT_CHK      ( 0 ),
      .USE_EMBEDDED_CONSTRAINT( 0 ),
      .USE_MEM_INIT        ( 0 ),
      .WAKEUP_TIME         ( "disable_sleep" ),
      .WRITE_DATA_WIDTH_A  ( 576 ),
      .WRITE_MODE_B        ( "read_first" )
   ) u_rows (
      .dbiterrb       ( ),
      .doutb          ( qp_d ),
      .sbiterrb       ( ),
      .addra          ( fw_row ),
      .addrb          ( raddr ),
      .clka           ( clk ),
      .clkb           ( clk ),
      .dina           ( fw_data ),
      .ena            ( fw_en ),
      .enb            ( 1'b1 ),
      .injectdbiterra ( 1'b0 ),
      .injectsbiterra ( 1'b0 ),
      .regceb         ( 1'b1 ),
      .rstb           ( 1'b0 ),
      .sleep          ( 1'b0 ),
      .wea            ( fw_en )
   );
`else
   reg [575:0] rows [0:(1 << RB) - 1];
   reg [575:0] qp   [0:RL-2];
   always @(posedge clk) begin
      if (fw_en) rows[fw_row] <= fw_data;
      qp[0] <= rows[raddr];
      for (i = 1; i < RL - 1; i = i + 1) qp[i] <= qp[i-1];
   end
   assign qp_d = qp[RL-2];
`endif

   // ---- the scrub: every set's tags cleared, a set a cycle; a redirect meanwhile waits ----
   reg  [SB-1:0] scr_set;
   reg           pend;
   reg  [VW-1:0] pend_a;
   wire          scr_end = scr && scr_set == {SB{1'b1}};
   always @(posedge clk) begin
      if (reset) begin scr <= 1'b0; pend <= 1'b0; end
      else begin
         if (scrub) begin scr <= 1'b1; scr_set <= {SB{1'b0}}; end
         else if (scr) begin scr <= !scr_end; scr_set <= scr_set + 1'b1; end
         // the scrub's own redirect (it comes with one: nothing else restarts the store) and any later
         // one wait for its end
         if ((scrub || scr) && redir) begin pend <= 1'b1; pend_a <= redir_a; end
         else if (scr_end) pend <= 1'b0;
         if (scrub && !redir) $fatal(1, "ts_store: a scrub with no redirect");
      end
   end

   // ---- the lookup pipeline, confirm and miss ----
   wire          lk_int = ar_v;                           // the arriving row's successor
   always @(posedge clk) begin
      l1_v     <= !reset && (scr ? scr_end && (pend || redir) : redir || (lk_int && !squash));
      l1_a     <= scr ? (redir ? redir_a : pend_a) : l0_a;
      l1_train <= scr ? 1'b0 : redir ? redir_link : 1'b1;
      l1_prev  <= redir ? last_fill : sp[RS-1];
      l1_pp    <= redir ? last_pp : spp[RS-1];
      l1_pk    <= cls(a_kind);
      l1_call  <= sc[RS-1];
      if (reset || redir || squash || use_ex || scr) ex_v <= 1'b0;
      if (l1_v && !redir && !squash && !scr) begin
         ex_v     <= 1'b1;
         ex_hit   <= h0 || h1;
         ex_row   <= {set_of(l1_a), h1};
         ex_vic   <= vic;
         ex_a     <= l1_a;
         ex_train <= l1_train;
         ex_prev  <= l1_prev;
         ex_pp    <= l1_pp;
         ex_pk    <= l1_pk;
         ex_call  <= l1_call;
      end
      qd_v    <= !reset && ar_v;
      qd_head <= sh[RS-1];
      qd_row  <= sp[RS-1];
      qd_e    <= {q_a, succ != a_fall, succ, a_pdet, q_n1, q[UB-1:0]};
      miss    <= lk_miss;
      if (lk_miss) begin
         miss_a <= ex_a;
         mp_set <= set_of(ex_a);
         mp_key <= {1'b1, ctx, ex_a[VW-1:SB]};
         mp_way <= ex_vic;
         mp_train <= ex_train;
         mp_prev  <= ex_prev;
         mp_pp    <= ex_pp;
         mp_pk    <= ex_pk;
         mp_call  <= ex_call;
      end
      mp <= !reset && !redir && !scr && (lk_miss || (mp && !fw_en));
      if (fw_en) begin last_fill <= fw_row; last_pp <= mp_prev; end
      if (fw_en && !mp) $fatal(1, "ts_store: a fill with no miss waiting for it");
   end
   // one write port each: the fill, else the scrub, else an inside branch's drop
   wire          tw0  = fw_en ? !mp_way : scr || (inv_v && !inv_row[0]);
   wire          tw1  = fw_en ?  mp_way : scr || (inv_v &&  inv_row[0]);
   wire [SB-1:0] tw_s = fw_en ? mp_set : scr ? scr_set : inv_row[RB-1:1];
   wire [EW-1:0] tw_d = fw_en ? mp_key : {EW{1'b0}};
   always @(posedge clk) if (tw0) tag0[tw_s] <= tw_d;
   always @(posedge clk) if (tw1) tag1[tw_s] <= tw_d;
   wire          lru_we = fw_en || (l1_v && (h0 || h1));
   wire [SB-1:0] lru_ix = fw_en ? mp_set : set_of(l1_a);
   wire          lru_d  = fw_en ? !mp_way : !h1;
   always @(posedge clk) if (lru_we) lru[lru_ix] <= lru_d;
   // training: the predecessor's successor row, at a restart or a fill; a return row's also teaches its
   // call row whenever its successor is known (the row stack learns even while pred serves)
   wire          pw_en  = fw_en ? mp_train : restart && ex_train;
   wire [RB-1:0] pw_ix  = fw_en ? ph(mp_prev, mp_pp) : ph(ex_prev, ex_pp);
   wire [RB:0]   pw_d   = {1'b1, fw_en ? fw_row : ex_row};
   wire [RB:0]   rw_c   = fw_en ? mp_call : ex_call;
   wire          rw_en  = (fw_en ? mp_train : use_ex && ex_hit && ex_train) && (fw_en ? mp_pk : ex_pk) == C_RET && rw_c[RB];
   always @(posedge clk) begin
      if (pw_en) pred[pw_ix] <= pw_d;
      if (rw_en) rret[rw_c[RB-1:0]] <= {1'b1, fw_en ? fw_row : ex_row};
   end
   // a row's end, as the fill wrote it
   always @(posedge clk) if (fw_en) rk[fw_row] <= cls(fw_lu[45:43]);

   // ---- delivery ----
   (* ram_style = "distributed" *) reg [DW-1:0] fifo [0:FD-1];
   reg  [FB-1:0] f_wp, f_rp;
   reg  [2:0]    pos;                                     // the head row's next uop
   wire [DW-1:0] fh  = fifo[f_rp];
   wire [2:0]    fn1 = fh[UB+2:UB];
   wire          r_tk;
   wire [VW-1:0] r_tgt;
   always @(posedge clk) if (push) fifo[f_wp] <= {qd_row, qd_e};
   assign {u_row, u_a, r_tk, r_tgt, u_pdet} = fh[DW-1:UB+3];
   // the bundle: uops pos to e, e the first at or after pos that is the row's last or ends a bundle,
   // at most pos + 3
   reg  [4*UW-1:0] b_u;
   reg  [1:0]    b_n1;
   reg           b_end, b_fo;
   reg  [10:0]   b_off;                                   // a followed transfer's target: the next uop's offset
   reg  [3:0]    b_ix;
   reg  [UW-1:0] b_w;
   integer       bj;
   always @* begin
      b_u = {4*UW{1'b0}};  b_n1 = 2'd3;  b_end = 1'b0;  b_fo = 1'b0;  b_off = 11'd0;
      for (bj = 0; bj < 4; bj = bj + 1) begin
         b_ix = {1'b0, pos} + bj[3:0];
         b_w  = fh[b_ix[2:0] * UW +: UW];
         if (!b_ix[3]) b_u[bj*UW +: UW] = b_w;
         if (!b_end && !b_ix[3] && (b_ix[2:0] == fn1 || b_w[42])) begin
            b_end = 1'b1;  b_n1 = bj[1:0];  b_fo = b_ix[2:0] != fn1;
         end
      end
      b_ix  = {1'b0, pos} + {2'b00, b_n1} + 4'd1;
      b_w   = fh[b_ix[2:0] * UW +: UW];
      b_off = b_w[41:31];
   end
   assign u_v     = f_cnt != 0;
   assign u_uops  = b_u;
   assign u_n1    = b_n1;
   assign u_first = pos == 3'd0;
   assign u_last  = {1'b0, pos} + {2'b00, b_n1} == {1'b0, fn1};
   assign u_tk    = u_last ? r_tk : b_fo;
   assign u_tgt   = u_last ? r_tgt : {u_a[VW-1:11], b_off};
   wire          pop = u_take && u_last;
   always @(posedge clk) begin
      if (reset || redir) begin
         f_wp <= {FB{1'b0}}; f_rp <= {FB{1'b0}}; f_cnt <= {(FB+1){1'b0}}; pos <= 3'd0;
      end else begin
         if (push) f_wp <= f_wp + 1'b1;
         if (pop)  f_rp <= f_rp + 1'b1;
         f_cnt <= f_cnt + {{FB{1'b0}}, push} - {{FB{1'b0}}, pop};
         if (u_take) pos <= u_last ? 3'd0 : pos + {1'b0, b_n1} + 3'd1;
      end
      if (!reset && u_take && !u_v) $fatal(1, "ts_store: a take with nothing to deliver");
      if (!reset && push && !pop && {{(31-FB){1'b0}}, f_cnt} == FD) $fatal(1, "ts_store: the FIFO overflowed");
      if (!reset && ex_v && l1_v && !redir && !squash && !use_ex)
         $fatal(1, "ts_store: a lookup's answer overwrote one not yet used");
   end
endmodule
`default_nettype wire
