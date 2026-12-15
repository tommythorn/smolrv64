`default_nettype none
// ts_store: the trace store's read side, fill write and delivery (docs/PLAN-2026-12-08-trace-cache.md,
// "The POR's store in RTL" and "Integration"). 2-way set-associative blocks of eight uops, one block
// per URAM row, tags read in sequence with the rows.
//
// A trace is keyed by its start address A (VA[38:1], halfwords) and the context ctx (the epoch,
// privilege, FS and VS off). Set = A[SB-1:0] ^ A[2SB-1:SB], tag = A[VW-1:SB]: the pair gives A back,
// so a tag hit is exact. Its row is {set, way}.
//
// A row (448 bits): NU uops of UW bits, then n-1 (3), a spare bit, the taken successor's A (VW: a
// branch's or a JAL's target), and the row's own A (VW). A uop is {kind, last, page offset, RVC, the
// instruction}; the not-taken successor is the last instruction's fall-through.
//
//   issue    cur, the next row, goes to the URAM; block RAMs whose address register IS cur's D input
//            name the row after it, one cycle later. That is the next-row loop, and it predicts the
//            way too: a row has two successors, taken (pt) and not (pn), and a 2-bit counter (dc)
//            that learns every choice the predictor makes at the row's arrival picks one; a return
//            row's is the row stack's top. A row's end (rk: a call, a return or other, written by
//            the fill) says which; a
//            call row pushes the row after its return (rret[call row]) on the row stack, whose
//            pointer is ts_pred's return stack's whenever the stream restarts.
//   P        a row's data RL-1 cycles after its issue. Its last instruction's address goes to the row
//            predictor (ts_pred), which reads its tables.
//   arrive   a cycle later the predictor's answer picks the row's successor (the taken target, the
//            fall-through, or a predicted jalr target), and a tag lookup of it starts.
//            A branch row the predictor sends against its counter's choice restarts the stream at
//            its other successor the next cycle; that row is confirmed like any other.
//   confirm  a cycle after it arrives, the row is checked against the lookup its predecessor started:
//            the same row, or a restart at the lookup's row (training the predecessor's successor
//            in its direction) or a miss. A row that fails undoes its prediction (undo). The first
//            row after a restart came from a lookup and needs no check: it goes to the FIFO as it
//            arrives.
//   deliver  confirmed rows wait in an FD-deep FIFO with their prediction; dispatch takes uops 0-3,
//            then 4-7 of a row. A row that enters an empty FIFO is its head in the same cycle.
//
// A redirect squashes everything and looks its address up; with nothing in flight, a hit restarts
// the store from the tag compare, a cycle before any other lookup's answer. The redirect's own cycle
// already loads cur with the address's set in the way it last hit (wg): a hit there issues at the
// compare, a cycle earlier. A miss stops the store and reports the
// address; the fill builds the row and writes it (fw_en), and the store restarts at that row.
// scrub clears every tag (the epoch wrapped); a redirect meanwhile waits for it.
module ts_store #(
   parameter integer RL  = 3,      // URAM read latency, address register included
   parameter integer SB  = 13,     // set bits: 8 K sets x 2 ways = 16 K rows
   parameter integer VW  = 38,     // a trace's start address: VA[38:1]
   parameter integer CW  = 12,     // context: the epoch, privilege, FS and VS off
   parameter integer UW  = 46,     // uop bits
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
   output reg  [10:0]        p_fh,          // ...its followed transfers' page offsets, folded as the history folds them
   output reg  [2:0]         p_fk,          // ...and their count
   output wire               ar_v,          // a row arrives and stands
   output reg  [2:0]         a_kind,        // ...its last instruction's kind
   output reg  [VW-1:0]      a_fall,        // ...and fall-through
   input  wire               a_tk,
   input  wire [VW-1:0]      a_tgt,
   input  wire [PDW-1:0]     a_pdet,
   input  wire [10:0]        a_ghr,         // the path history before the arriving row
   output wire               undo,          // the row that arrived last cycle did not stand
   input  wire [RASB-1:0]    ras_sp,        // ts_pred's return stack pointer, next cycle
   input  wire               inv_v,         // drop the trace in this row
   input  wire [SB:0]        inv_row,
   // a miss: the store waits for the fill or a redirect
   output reg                miss,
   output reg  [VW-1:0]      miss_a,
   // fill: the row for the last miss
   input  wire               fw_en,
   input  wire [NU*UW+4+2*VW-1:0] fw_data,   // a row
   // delivery, four uops at a time: uops 0-3, then 4-7 (a uop with its end bit set, not the row's
   // last, is a followed taken transfer: its target is the next uop)
   output wire               u_v,
   output wire [4*UW-1:0]    u_uops,
   output wire [1:0]         u_n1,          // uops valid - 1
   output wire               u_first,       // uops 0-3 of a trace
   output wire               u_last,        // the trace's last uops
   output wire [VW-1:0]      u_a,           // the trace's start address
   output wire [SB:0]        u_row,         // ...its row
   output wire               u_tk,          // the bundle's last instruction is predicted to leave the sequence...
   output wire [VW-1:0]      u_tgt,         // ...to here
   output wire [PDW-1:0]     u_pdet,        // the trace's last instruction's details
   output wire [4*11-1:0]    u_ghr,         // each uop's path history before it
   input  wire               u_take,
   output reg                err            // a row went to the FIFO for an address its lookup did not ask for
);
   localparam integer TG = VW - SB;                       // tag bits
   localparam integer RB = SB + 1;                        // row bits: {set, way}
   localparam integer EW = 1 + CW + TG;                   // a tag entry: {valid, ctx, tag}
   localparam integer UB = NU * UW;                       // 368
   localparam integer RW = UB + 4 + 2 * VW;               // a row: 448
   localparam integer DW = RB + NU * 11 + VW + 1 + VW + PDW + 3 + UB;   // a FIFO entry: {row, histories, A, tk, tgt, pdet, n-1, uops}
   localparam integer FB = $clog2(FD);
   localparam integer RS = RL;                            // issue to arrival
   localparam [2:0]   K_NONE = 3'd0, K_BR = 3'd1, K_JAL = 3'd2, K_CALLD = 3'd3, K_CALLI = 3'd5, K_RET = 3'd6;
   localparam [1:0]   C_OTH = 2'd0, C_CALL = 2'd2, C_RET = 2'd3;   // a row's end, for the loop
   function [1:0] cls(input [2:0] kd);
      cls = kd == K_CALLD || kd == K_CALLI ? C_CALL : kd == K_RET ? C_RET : C_OTH;
   endfunction

   /* verilator lint_off UNUSEDSIGNAL */   // the set is the low 2*SB bits folded; the tag holds all of them
   function [SB-1:0] set_of(input [VW-1:0] a); set_of = a[SB-1:0] ^ a[2*SB-1:SB]; endfunction
   /* verilator lint_on UNUSEDSIGNAL */

   // ---- the row's fields: at P (the URAM's data) and at arrival (q) ----
   wire [RW-1:0] qp_d;                                    // the URAM's data, RL cycles after the issue
   wire [2:0]    p_n1  = qp_d[UB+2:UB];
   wire [VW-1:0] p_a   = qp_d[UB+4+VW +: VW];
   wire [UW-1:0] p_lu  = qp_d[p_n1 * UW +: UW];           // the last uop
   wire [10:0]   p_off = p_lu[41:31];
   wire          p_rvc = p_lu[30];
   wire [VW-1:0] p_ins = {p_a[VW-1:11], p_off};           // the last instruction's first halfword
   assign p_last = p_ins + {{(VW-1){1'b0}}, !p_rvc};
   // the row's followed transfers (an end bit before its last), in order: each shifts the path history
   // and XORs its offset in, as a row's own last transfer does in ts_pred; p_ph/p_pk are the same
   // up to each uop, the part of the row its own history has
   integer fi;
   reg  [NU*11-1:0] p_ph;
   reg  [NU*3-1:0]  p_pk;
   always @* begin
      p_fh = 11'd0;  p_fk = 3'd0;
      for (fi = 0; fi < NU; fi = fi + 1) begin
         p_ph[fi*11 +: 11] = p_fh;  p_pk[fi*3 +: 3] = p_fk;
         if (fi[2:0] < p_n1 && qp_d[fi*UW + 42]) begin
            p_fh = {p_fh[9:0], 1'b0} ^ qp_d[fi*UW + 31 +: 11];  p_fk = p_fk + 3'd1;
         end
      end
   end
   // at arrival, each uop's history: the row's, then the row's followed transfers before the uop
   reg  [NU*11-1:0] a_ph;
   reg  [NU*3-1:0]  a_pk;
   reg  [NU*11-1:0] a_uh;
   integer fj;
   always @* for (fj = 0; fj < NU; fj = fj + 1) a_uh[fj*11 +: 11] = (a_ghr << a_pk[fj*3 +: 3]) ^ a_ph[fj*11 +: 11];
   reg  [RW-1:0] q;
   wire [2:0]    q_n1  = q[UB+2:UB];
   wire [VW-1:0] q_at  = q[UB+4 +: VW];
   wire [VW-1:0] q_a   = q[UB+4+VW +: VW];

   // ---- issue state ----
   reg  [RB-1:0] cur;                                     // the next row to issue
   reg           cv, cur_head;
   reg  [RB:0]   nxt, nxn;                                // cur's successors: {valid, row}
   reg  [1:0]    nc;                                      // ...and its counter

   // ---- in flight: issued rows, RS stages ----
   reg  [RS-1:0] sv;                                      // a row in flight
   reg  [RS-1:0] sh;                                      // it is the first row after a restart
   reg  [RB-1:0] sp [0:RS-1];                             // its row
   reg  [RB:0]   sc [0:RS-1];                             // a return row: the call row it popped
   reg  [1:0]    sd [0:RS-1];                             // its counter, as it was read
   reg  [RB:0]   sa [0:RS-1];                             // the successor its counter did not pick
   wire          squash;                                  // a confirm failed: every younger row dies
   reg           scr;                                     // scrubbing
   reg           er_q;                                    // the row before disagreed with its counter
   assign ar_v   = sv[RS-1] && !squash && !redir && !scr && !er_q;

   // ---- the arriving row's successor and prediction ----
   wire [VW-1:0] succ = a_kind == K_BR ? (a_tk ? q_at : a_fall)
                      : a_kind == K_JAL || a_kind == K_CALLD ? q_at
                      : a_kind == K_NONE ? a_fall : a_tgt;

   wire          a_dir = succ != a_fall;
   wire [DW-RB-1:0] a_e = {a_uh, q_a, a_dir, succ, a_pdet, q_n1, q[UB-1:0]};   // its FIFO entry but the row
   // the arriving row's counter learns the predictor's choice
   wire [1:0]    a_c   = sd[RS-1];
   wire [1:0]    a_cn  = a_dir ? (a_c == 2'b11 ? a_c : a_c + 2'b01) : (a_c == 2'b00 ? a_c : a_c - 2'b01);
   always @(posedge clk) if (ar_v) dc[sp[RS-1]] <= a_cn;
   // A branch row the predictor sends the other way than its counter did: every row issued after it
   // is wrong, and the next cycle the stream restarts at the other successor, which the lookup the
   // row starts now still confirms.
   wire          er    = ar_v && a_kind == K_BR && a_tk != sd[RS-1][1] && sa[RS-1][RB];
   reg  [RB-1:0] er_row;
   wire          ers   = er_q && !squash && !redir && !scr;
   always @(posedge clk) begin
      er_q   <= !reset && er;
      er_row <= sa[RS-1][RB-1:0];
   end

   // ---- the tag lookup: L0 request, L1 tag RAMs read, then ex ----
   reg           pend;                                    // a redirect waits for the scrub (below)
   reg  [VW-1:0] pend_a;
   wire [VW-1:0] l0_a   = redir || scr ? (redir ? redir_a : pend_a) : succ;   // the address looked up
   reg           l1_v, l1_train;
   reg           l1_rd;                                   // a redirect's lookup: nothing is in flight
   reg  [VW-1:0] l1_a;
   reg  [RB-1:0] l1_prev;
   reg  [1:0]    l1_pk;                                   // the predecessor's end
   reg           l1_d, ex_d, mp_d;                        // ...and its direction (taken)
   reg  [RB:0]   l1_call;                                 // a return row's call row (from the row stack)
   reg  [RB-1:0] last_fill;
   (* ram_style = "block" *) reg [EW-1:0] tag0 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg [EW-1:0] tag1 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg          lru  [0:(1 << SB) - 1];   // the way to replace
   reg  [EW-1:0] e0, e1;
   reg           e_lru;
   // the way a set last hit or was filled in, by the set's low WB bits: the redirect's guess
   localparam integer WB = 10;
   (* ram_style = "distributed" *) reg wg_t [0:(1 << WB) - 1];
   wire [SB-1:0] r_set = set_of(redir_a);
   wire          wg    = wg_t[r_set[WB-1:0]];
   reg           g_q, g_w;                                // cur holds the redirect's set in way g_w
   integer z;
   initial for (z = 0; z < (1 << SB); z = z + 1) begin tag0[z] = {EW{1'b0}}; tag1[z] = {EW{1'b0}}; lru[z] = 1'b0; end
   initial for (z = 0; z < (1 << WB); z = z + 1) wg_t[z] = 1'b0;
   always @(posedge clk) begin
      e0    <= tag0[set_of(l0_a)];
      e1    <= tag1[set_of(l0_a)];
      e_lru <= lru[set_of(l0_a)];
   end
   // The compare sees the tags as the read's own cycle leaves them: a fill meeting a redirect, the
   // scrub's last set or a drop writes the set the lookup reads, and the write wins.
   wire          tw0, tw1;                                // the tag writes (below)
   wire [SB-1:0] tw_s;
   wire [EW-1:0] tw_d;
   reg           w0, w1;
   reg  [SB-1:0] w_s;
   reg  [EW-1:0] w_d;
   always @(posedge clk) begin w0 <= tw0; w1 <= tw1; w_s <= tw_s; w_d <= tw_d; end
   wire          ws  = w_s == set_of(l1_a);
   wire          b0  = w0 && ws, b1 = w1 && ws;           // the way the write replaced
   wire [EW-1:0] key = {1'b1, ctx, l1_a[VW-1:SB]};
   wire          wk  = w_d == key;
   wire          h0  = b0 ? wk : e0 == key;
   wire          h1  = b1 ? wk : e1 == key;
   wire          vic = !(b0 ? w_d[EW-1] : e0[EW-1]) ? 1'b0 : !(b1 ? w_d[EW-1] : e1[EW-1]) ? 1'b1 : e_lru;

   // ex: the lookup's answer, waiting for the row it confirms (or for nothing to be in flight)
   reg           ex_v, ex_hit, ex_train, ex_vic;
   reg  [VW-1:0] ex_a;
   reg  [RB-1:0] ex_row, ex_prev;
   reg  [1:0]    ex_pk;
   reg  [RB:0]   ex_call;

   // ---- confirm: the arrived row, a cycle later ----
   reg           qd_v;
   reg  [RB-1:0] qd_row;
   reg  [VW-1:0] qd_a;                                    // its start address
   reg  [VW-1:0] hd_a;                                    // the address the restart's first row is for
   reg  [DW-RB-1:0] qd_e;                                 // its FIFO entry but the row
   wire          qd_ok  = ex_v && ex_hit && ex_row == qd_row;
   assign squash        = qd_v && !qd_ok;
   assign undo          = squash;
   wire          pa     = ar_v && sh[RS-1];               // the first row after a restart, as it arrives
   wire          pq     = qd_v && qd_ok;                  // a confirmed row
   wire          push   = pa || pq;
   wire          idle   = sv == 0 && !qd_v && !cv;        // nothing issued or waiting to be
   wire          ex_act = ex_v && (squash || idle) && !redir;           // no row matched: act on ex
   wire          use_ex = ex_v && (squash || idle || pq);
   wire          dr      = l1_v && l1_rd && (h0 || h1) && !redir && !scr;   // a redirect's hit: restart at once
   wire          g_ok    = g_q && dr && h1 == g_w;        // ...in the way cur already holds: issue it now
   wire          restart = (ex_act && ex_hit) || dr;
   wire          rs_ld   = restart && !g_ok;              // a restart loads cur
   wire [RB-1:0] rs_row  = dr ? {set_of(l1_a), h1} : ex_row;
   wire          frs     = fw_en && !redir;               // the filled row: restart at it, trained
   wire          lk_miss = ex_act && !ex_hit;

   // the fill's row and its tag
   reg           mp;                                      // a miss waits for its fill
   reg  [SB-1:0] mp_set;
   reg  [EW-1:0] mp_key;
   reg           mp_way, mp_train;
   reg  [RB-1:0] mp_prev;
   reg  [1:0]    mp_pk;
   reg  [RB:0]   mp_call;
   wire [RB-1:0] fw_row = {mp_set, mp_way};

   wire [2:0]    fw_n1 = fw_data[UB+2:UB];                // the filled row's last uop
   wire [UW-1:0] fw_lu = fw_data[fw_n1 * UW +: UW];

   // ---- issue ----
   (* ram_style = "block" *) reg [RB:0] pt    [0:(1 << RB) - 1];   // {valid, row}: the taken successor
   (* ram_style = "block" *) reg [RB:0] pn    [0:(1 << RB) - 1];   // ...and the not-taken one
   (* ram_style = "block" *) reg [1:0]  dc    [0:(1 << RB) - 1];   // the direction: a 2-bit counter
   (* ram_style = "block" *) reg [RB:0] rret  [0:(1 << RB) - 1];   // a call row: the row after its return
   (* ram_style = "block" *) reg [1:0]  rk    [0:(1 << RB) - 1];   // a row's end (C_*)
   initial for (z = 0; z < (1 << RB); z = z + 1) begin
      pt[z] = {(RB+1){1'b0}}; pn[z] = {(RB+1){1'b0}}; dc[z] = 2'b01; rret[z] = {(RB+1){1'b0}}; rk[z] = C_OTH;
   end
   localparam integer NR = 1 << RASB;
   reg  [RB:0]   rs_ret  [0:NR-1];                        // the row stack: the row after the return...
   reg  [RB-1:0] rs_call [0:NR-1];                        // ...and the call row that pushed it
   reg  [RASB-1:0] rsp;
   reg  [RB:0]   rrq;
   reg  [1:0]    ck;
   wire          rs_hit = ck == C_RET && rs_ret[rsp][RB];
   wire [RB:0]   nsel   = rs_hit ? rs_ret[rsp] : nc[1] ? nxt : nxn;
   reg  [FB:0]   f_cnt;
   integer       k, inflight;
   always @* begin
      inflight = 0;
      for (k = 0; k < RS; k = k + 1) inflight = inflight + {31'd0, sv[k]};
   end
   wire          credit = {{(31-FB){1'b0}}, f_cnt} + inflight + {31'd0, qd_v} < FD;
   wire          g_new  = redir && !scr;                  // a redirect's guess loads cur
   wire          iss    = cv && credit && !squash && !redir && !er_q && (!g_q || g_ok);
   wire [RB-1:0] cur_d  = frs ? fw_row : rs_ld ? rs_row : ers ? er_row : g_new ? {r_set, wg} : iss ? nsel[RB-1:0] : cur;
   wire          cv_d   = frs || rs_ld || ers || g_new
                       || (cv && !squash && !redir && !er_q && (!g_q || g_ok) && !(iss && !nsel[RB]));
   always @(posedge clk) begin
      nxt      <= pt[cur_d];
      nxn      <= pn[cur_d];
      nc       <= dc[cur_d];
      rrq      <= rret[cur_d];
      ck       <= frs ? cls(fw_lu[45:43]) : rk[cur_d];    // the filled row's end, as it is written
      if (frs || rs_ld || ers || g_new) rsp <= ras_sp;
      else if (iss && ck == C_CALL) begin
         rs_ret[rsp + 1'b1] <= rrq;  rs_call[rsp + 1'b1] <= cur;  rsp <= rsp + 1'b1;
      end else if (iss && ck == C_RET) rsp <= rsp - 1'b1;
      cur      <= cur_d;
      cv       <= !reset && !scr && cv_d;
      cur_head <= frs || rs_ld || g_new || (cur_head && !iss);
      g_q      <= !reset && g_new;
      g_w      <= wg;
   end

   // ---- the rows: the URAMs' address register loads with cur; RL-1 cycles from the issue to P,
   // one more to arrival ----
   reg  [RB-1:0] raddr;
   integer i;
   always @(posedge clk) begin
      raddr <= cur_d;                                     // cur's copy, for the URAMs
      sv    <= reset || squash || redir || scr || er_q ? {RS{1'b0}} : {sv[RS-2:0], iss};
      sh    <= {sh[RS-2:0], cur_head};
      sp[0] <= cur;
      sc[0] <= {ck == C_RET, rs_call[rsp]};
      sd[0] <= nc;
      sa[0] <= nc[1] ? nxn : nxt;
      for (i = 1; i < RS; i = i + 1) begin sp[i] <= sp[i-1]; sc[i] <= sc[i-1]; sd[i] <= sd[i-1]; sa[i] <= sa[i-1]; end
      q      <= qp_d;
      a_ph   <= p_ph;
      a_pk   <= p_pk;
      a_kind <= p_lu[45:43];
      a_fall <= p_last + 1'b1;
   end

`ifdef SYNTHESIS
   xpm_memory_sdpram #(
      .ADDR_WIDTH_A        ( RB ),
      .ADDR_WIDTH_B        ( RB ),
      .AUTO_SLEEP_TIME     ( 0 ),
      .BYTE_WRITE_WIDTH_A  ( RW ),
      .CASCADE_HEIGHT      ( 4 ),
      .CLOCKING_MODE       ( "common_clock" ),
      .ECC_MODE            ( "no_ecc" ),
      .MEMORY_INIT_FILE    ( "none" ),
      .MEMORY_INIT_PARAM   ( "" ),
      .MEMORY_OPTIMIZATION ( "true" ),
      .MEMORY_PRIMITIVE    ( "ultra" ),
      .MEMORY_SIZE         ( RW * (1 << RB) ),
      .MESSAGE_CONTROL     ( 0 ),
      .READ_DATA_WIDTH_B   ( RW ),
      .READ_LATENCY_B      ( RL - 1 ),
      .READ_RESET_VALUE_B  ( "0" ),
      .RST_MODE_A          ( "SYNC" ),
      .RST_MODE_B          ( "SYNC" ),
      .SIM_ASSERT_CHK      ( 0 ),
      .USE_EMBEDDED_CONSTRAINT( 0 ),
      .USE_MEM_INIT        ( 0 ),
      .WAKEUP_TIME         ( "disable_sleep" ),
      .WRITE_DATA_WIDTH_A  ( RW ),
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
   reg [RW-1:0] rows [0:(1 << RB) - 1];
   reg [RW-1:0] qp   [0:RL-2];
   always @(posedge clk) begin
      if (fw_en) rows[fw_row] <= fw_data;
      qp[0] <= rows[raddr];
      for (i = 1; i < RL - 1; i = i + 1) qp[i] <= qp[i-1];
   end
   assign qp_d = qp[RL-2];
`endif

   // ---- the scrub: every set's tags cleared, a set a cycle; a redirect meanwhile waits ----
   reg  [SB-1:0] scr_set;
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
      l1_a     <= l0_a;
      l1_train <= scr ? 1'b0 : redir ? redir_link : 1'b1;
      l1_rd    <= redir && !scr;
      l1_prev  <= redir ? last_fill : sp[RS-1];
      l1_pk    <= cls(a_kind);
      l1_d     <= a_dir;
      l1_call  <= sc[RS-1];
      if (reset || redir || squash || use_ex || scr) ex_v <= 1'b0;
      if (l1_v && !redir && !squash && !scr && !dr) begin
         ex_v     <= 1'b1;
         ex_hit   <= h0 || h1;
         ex_row   <= {set_of(l1_a), h1};
         ex_vic   <= vic;
         ex_a     <= l1_a;
         ex_train <= l1_train;
         ex_prev  <= l1_prev;
         ex_pk    <= l1_pk;
         ex_d     <= l1_d;
         ex_call  <= l1_call;
      end
      qd_v    <= !reset && ar_v && !sh[RS-1];
      qd_row  <= sp[RS-1];
      qd_a    <= q_a;
      if (frs || restart) hd_a <= frs ? miss_a : dr ? l1_a : ex_a;
      qd_e    <= a_e;
      miss    <= lk_miss;
      if (lk_miss) begin
         miss_a <= ex_a;
         mp_set <= set_of(ex_a);
         mp_key <= {1'b1, ctx, ex_a[VW-1:SB]};
         mp_way <= ex_vic;
         mp_train <= ex_train;
         mp_prev  <= ex_prev;
         mp_pk    <= ex_pk;
         mp_d     <= ex_d;
         mp_call  <= ex_call;
      end
      mp <= !reset && !redir && !scr && (lk_miss || (mp && !fw_en));
      if (fw_en) last_fill <= fw_row;
      if (fw_en && !mp) $fatal(1, "ts_store: a fill with no miss waiting for it");
   end
   // one write port each: the fill, else the scrub, else an inside branch's drop
   assign        tw0  = fw_en ? !mp_way : scr || (inv_v && !inv_row[0]);
   assign        tw1  = fw_en ?  mp_way : scr || (inv_v &&  inv_row[0]);
   assign        tw_s = fw_en ? mp_set : scr ? scr_set : inv_row[RB-1:1];
   assign        tw_d = fw_en ? mp_key : {EW{1'b0}};
   always @(posedge clk) if (tw0) tag0[tw_s] <= tw_d;
   always @(posedge clk) if (tw1) tag1[tw_s] <= tw_d;
   wire          lru_we = fw_en || (l1_v && (h0 || h1));
   wire [SB-1:0] lru_ix = fw_en ? mp_set : set_of(l1_a);
   wire          lru_d  = fw_en ? !mp_way : !h1;
   always @(posedge clk) if (lru_we) lru[lru_ix] <= lru_d;
   always @(posedge clk) if (lru_we) wg_t[lru_ix[WB-1:0]] <= !lru_d;
   // training: the predecessor's successor row in its direction, at a restart or a fill; a return row's also teaches its
   // call row whenever its successor is known (the row stack learns even while the successors serve)
   wire          pw_en  = fw_en ? mp_train : ex_act && ex_hit && ex_train;
   wire [RB-1:0] pw_ix  = fw_en ? mp_prev : ex_prev;
   wire [RB:0]   pw_d   = {1'b1, fw_en ? fw_row : ex_row};
   wire          pw_t   = fw_en ? mp_d : ex_d;
   wire [RB:0]   rw_c   = fw_en ? mp_call : ex_call;
   wire          rw_en  = (fw_en ? mp_train : use_ex && ex_hit && ex_train) && (fw_en ? mp_pk : ex_pk) == C_RET && rw_c[RB];
   always @(posedge clk) begin
      if (pw_en && pw_t) pt[pw_ix] <= pw_d;
      if (pw_en && !pw_t) pn[pw_ix] <= pw_d;
      if (rw_en) rret[rw_c[RB-1:0]] <= {1'b1, fw_en ? fw_row : ex_row};
   end
   // a row's end, as the fill wrote it
   always @(posedge clk) if (fw_en) rk[fw_row] <= cls(fw_lu[45:43]);

   // ---- delivery ----
   (* ram_style = "distributed" *) reg [DW-1:0] fifo [0:FD-1];
   reg  [FB-1:0] f_wp, f_rp;
   reg           ph;                                      // uops 4-7 of the head row next
   // the entry a row enters with: the confirmed row (pq), else the restart's first (pa): pa with a row in
   // confirm asserts below. With the FIFO empty it is the head at once; its valid has no redirect in it
   // (a redirect flushes what the fetch register takes).
   wire [DW-1:0] pe  = qd_v ? {qd_row, qd_e} : {sp[RS-1], a_e};
   wire          f_e = f_cnt == 0;
   wire          pv  = (sv[RS-1] && sh[RS-1] && !squash && !scr && !er_q) || pq;
   wire [DW-1:0] fh  = f_e ? pe : fifo[f_rp];
   wire [2:0]    fn1 = fh[UB+2:UB];
   wire          r_tk;
   wire [VW-1:0] r_tgt;
   wire [UW-1:0] u3  = fh[3*UW +: UW];
   wire [UW-1:0] u4  = fh[4*UW +: UW];
   always @(posedge clk) if (push) fifo[f_wp] <= pe;
   wire [NU*11-1:0] f_uh;
   assign {u_row, f_uh, u_a, r_tk, r_tgt, u_pdet} = fh[DW-1:UB+3];
   assign u_ghr   = ph ? f_uh[NU*11-1:NU*11/2] : f_uh[NU*11/2-1:0];
   assign u_v     = !f_e || pv;
   assign u_uops  = ph ? fh[UB-1:UB/2] : fh[UB/2-1:0];
   assign u_n1    = ph || !fn1[2] ? fn1[1:0] : 2'd3;
   assign u_first = !ph;
   assign u_last  = ph || !fn1[2];
   // the bundle's last: the row's, or uop 3 followed to uop 4
   assign u_tk    = u_last ? r_tk : u3[42];
   assign u_tgt   = u_last ? r_tgt : {u_a[VW-1:11], u4[41:31]};
   wire          pop = u_take && u_last;
   wire          e_addr = !reset && (pa ? q_a != hd_a : pq && qd_a != ex_a);
   always @(posedge clk) begin
      if (reset || redir) begin
         f_wp <= {FB{1'b0}}; f_rp <= {FB{1'b0}}; f_cnt <= {(FB+1){1'b0}}; ph <= 1'b0;
      end else begin
         if (push) f_wp <= f_wp + 1'b1;
         if (pop)  f_rp <= f_rp + 1'b1;
         f_cnt <= f_cnt + {{FB{1'b0}}, push} - {{FB{1'b0}}, pop};
         if (u_take) ph <= !u_last;
      end
      if (!reset && u_take && !u_v) $fatal(1, "ts_store: a take with nothing to deliver");
      if (!reset && push && !pop && {{(31-FB){1'b0}}, f_cnt} == FD) $fatal(1, "ts_store: the FIFO overflowed");
      if (!reset && pa && qd_v) $fatal(1, "ts_store: a restart's first row arrived behind a row in flight");
      if (!reset && !redir && pv != push) $fatal(1, "ts_store: the head's bypass is not the row entering the FIFO");
      if (!reset && dr && ((cv && !g_q) || sv != 0 || qd_v || ex_v || fw_en))
         $fatal(1, "ts_store: a redirect's lookup hit with a row in flight");
      if (!reset && ex_v && l1_v && !redir && !squash && !use_ex)
         $fatal(1, "ts_store: a lookup's answer overwrote one not yet used");
      // every row the FIFO takes starts at the address asked for: the restart's, or the lookup's that confirmed it
      err <= e_addr;
      if (e_addr) $fatal(1, "ts_store: a row for %h went to the FIFO for %h", pa ? q_a : qd_a, pa ? hd_a : ex_a);
   end
endmodule
`default_nettype wire
