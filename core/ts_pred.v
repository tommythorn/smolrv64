`default_nettype none
// ts_pred: the trace store's row predictor (docs/PLAN-2026-12-08-trace-cache.md, "Integration").
//
// It predicts each row's LAST instruction, keyed by that instruction's last halfword's address, the
// key the core trains by (res_last):
//   a conditional branch  the bimodal counters, unless the YAGS corrector (indexed by the address
//                         and the history, 8-bit tags) holds the branch: taken or not (a_tk);
//   a return              the RAS's top (a_tgt); a call pushes its fall-through;
//   any other jalr        the indirect-target table (a_tgt);
//   a JAL, or no CTI      nothing to predict: the row gives the successor.
//
// TWO STAGES. The store shows the next row's last instruction a cycle before the row arrives (P);
// the tables read then, with the history as the row arriving in that same cycle (A) leaves it, so
// each row's corrector read has every older row's outcome. In A the answer is out, and if the row
// stands (a_v) the state steps: the history by phist_step at a predicted-taken transfer, the RAS
// pointer at a call or a return. A row the store squashes a cycle after it arrived (undo) put the
// state back to before it.
//
// THE DETAILS (a_pdet) are the core's {rsp, ghr, yhit, yctr, yidx, way, hit, ctr}: rsp and ghr as they
// stand before the instruction, which a redirect by it restores (smolrv64_core: rsp_step,
// phist_step); hit = 1 marks the row's predicted branch. A branch inside a trace (the frontend gives
// it hit = 0, ctr = 0 and its row in yctr/yidx/way) has the direction the fill gave it, not taken:
// when it resolves taken and its bimodal counter then no longer lets it inside, inv_v names its row,
// for the store to drop the trace and build it again.
//
// THE BIMODAL COUNTERS are {direction, confidence}: WEAK, STRONG, STRONGER, STRONGEST. A correct
// prediction steps WEAK to STRONG, and STRONG to STRONGER and STRONGER to STRONGEST each with
// probability p (an LFSR below k: p = k / 2^32); a wrong one drops any confidence to WEAK, and WEAK
// to the other direction. p adapts (Tommy): a STRONGEST counter found wrong halves k, and every 2^KI
// conditional branches resolved k climbs by k / 2^KS (and one), so a halving and about 2^KS ln 2
// climbs cancel at any p and the step is as rare as the confident counters' mispredictions demand.
// The LFSR leaps 8 steps a cycle, so draws a cycle or two apart share few bits. The fill (f_tk, f_in) builds a branch inside a trace only when its counter says not taken
// with confidence INC or more, and follows one to its target only when it says taken with
// confidence FB or more (f_fo; FB 4: never); any other branch ends the trace. A followed branch that resolves not taken drops its row
// like an inside one that resolves taken. To the core a counter is the 2-bit one it knows: WEAK is
// weak, the rest strong.
//
// Everything here is a hint: the core checks every CTI's predicted next PC.
module ts_pred #(
   parameter integer VW   = 38,     // halfword addresses, VA[38:1]
   parameter integer PCW  = 40,
   parameter integer GHL  = 11,
   parameter integer RASB = 3,
   parameter integer PDW  = 32,
   parameter integer RB   = 14,     // a store row
   parameter integer BB   = 12,     // bimodal entries: 4 K
   parameter integer YB   = 11,     // corrector entries: 2 K
   parameter integer YTW  = 8,
   parameter integer IB   = 9,      // indirect targets: 512
   parameter integer KA   = 1,      // p adapts (0: p stays 1/16)
   parameter integer KI   = 8,      // k's climb: one step every 2^KI conditional branches...
   parameter integer KS   = 4,      // ...of k / 2^KS
   parameter integer INC  = 3,      // the confidence a not-taken branch needs to sit inside a trace
   parameter integer FB   = 3       // ...and a taken one to be followed (4: never)
) (
   input  wire               clk,
   input  wire               reset,
   // P: the row arriving next cycle
   input  wire [VW-1:0]      p_last,        // its last instruction's last halfword
   input  wire [10:0]        p_fh,          // its followed transfers, folded (ts_store)
   input  wire [2:0]         p_fk,          // ...and their count
   // A: the row arriving now
   input  wire               a_v,           // it stands: its prediction is used
   input  wire [2:0]         a_kind,        // its last instruction's kind (ts_fill's K_*)
   input  wire [VW-1:0]      a_fall,        // ...and its fall-through (a call's return address)
   output wire               a_tk,          // a conditional branch: taken
   output wire [VW-1:0]      a_tgt,         // a jalr: its target
   output wire [PDW-1:0]     a_pdet,
   output wire [RASB+GHL-1:0] a_pre,        // {rsp, ghr} before the row
   output wire [RASB-1:0]    rsp_nx,        // the return stack's pointer next cycle (ts_store's row stack follows it)
   input  wire               undo,          // the row that arrived last cycle did not stand
   // redirect
   input  wire               rollback,
   input  wire [RASB-1:0]    rb_rsp,
   input  wire [GHL-1:0]     rb_ghr,
   // the fill's branches
   input  wire [VW-1:0]      f_a,
   output wire               f_tk,
   output wire               f_in,
   output wire               f_fo,
   // training
   input  wire               res_v,
   input  wire               res_cbr,
   input  wire               res_ret,
   input  wire               res_taken,
   input  wire [PDW-1:0]     res_pdet,
   input  wire [PCW-1:0]     res_tgt,
   input  wire [PCW-1:0]     res_last,
   output reg                inv_v,
   output reg  [RB-1:0]      inv_row
);
   localparam [2:0] K_NONE = 3'd0, K_BR = 3'd1, K_JAL = 3'd2, K_CALLD = 3'd3, K_JALR = 3'd4,
                    K_CALLI = 3'd5, K_RET = 3'd6;
   initial if (PDW != RASB + GHL + 1 + 2 + YB + 1 + 1 + 2 || RB != 2 + YB + 1)
      $fatal(1, "ts_pred: the details are {rsp, ghr, yhit, yctr, yidx, way, hit, ctr}, %0d bits, and an inside branch's row fills yctr, yidx and way",
             RASB + GHL + 1 + 2 + YB + 1 + 1 + 2);
   localparam integer YEW = YTW + 2;
   localparam [1:0]   INC2 = INC[1:0];
   localparam [2:0]   FB3  = FB[2:0];
   initial if (GHL > 11) $fatal(1, "ts_pred: the history folds page offsets (11 bits); GHL=%0d", GHL);

   // ---- the tables ----
   (* ram_style = "distributed" *) reg [2:0] bim [0:(1 << BB) - 1];   // {direction, confidence}
   (* ram_style = "block" *)       reg [YEW-1:0] yc [0:(1 << YB) - 1];
   (* ram_style = "block" *)       reg [VW-1:0] it [0:(1 << IB) - 1];
   reg  [VW-1:0]   ras [0:(1 << RASB) - 1];
   integer z;
   initial begin
      for (z = 0; z < (1 << BB); z = z + 1) bim[z] = 3'b000;
      for (z = 0; z < (1 << YB); z = z + 1) yc[z] = {YEW{1'b0}};
      for (z = 0; z < (1 << IB); z = z + 1) it[z] = {VW{1'b0}};
      for (z = 0; z < (1 << RASB); z = z + 1) ras[z] = {VW{1'b0}};
   end
   /* verilator lint_off UNUSEDSIGNAL */
   function [YTW-1:0] ytag(input [VW-1:0] a); ytag = a[YB+YTW-1:YB]; endfunction
   /* verilator lint_on UNUSEDSIGNAL */

   // ---- the speculative state ----
   reg  [GHL-1:0]  ghr, s_ghr;                            // s_*: before the row that last stood
   reg  [RASB-1:0] rsp, s_rsp;

   // ---- A: the answer ----
   reg  [VW-1:0]   a_last;
   reg  [GHL-1:0]  a_fh;
   reg  [2:0]      a_fk;
   reg  [2:0]      a_b3;
   wire [1:0]      a_bim = {a_b3[2], a_b3[2] ? a_b3[1:0] != 2'd0 : a_b3[1:0] == 2'd0};   // the core's 2-bit counter
   reg  [YEW-1:0]  a_ye;
   reg  [YB-1:0]   a_yi;
   reg  [VW-1:0]   a_it;
   wire            yhit  = a_ye[YEW-1:2] == ytag(a_last);
   wire [1:0]      yctr  = a_ye[1:0];
   assign a_tk   = yhit ? yctr[1] : a_bim[1];
   assign a_tgt  = a_kind == K_RET ? ras[rsp] : a_it;
   assign a_pre  = {rsp, ghr};
   assign a_pdet = a_kind == K_BR ? {rsp, ghr, yhit, yctr, a_yi, 1'b0, 1'b1, a_bim}
                                  : {rsp, ghr, 1'b0, 2'b01, {YB{1'b0}}, 1'b0, 1'b0, 2'b01};
   wire            call  = a_kind == K_CALLD || a_kind == K_CALLI;
   wire            taken = a_kind == K_BR ? a_tk : a_kind != K_NONE;
   // the path history: the row's followed transfers, then its last if it leaves the sequence
   wire [GHL-1:0]  ghr_f = (ghr << a_fk) ^ a_fh;
   wire [GHL-1:0]  ghr_n = rollback ? rb_ghr : undo ? s_ghr
                         : !a_v ? ghr : taken ? {ghr_f[GHL-2:0], 1'b0} ^ a_last[GHL-1:0] : ghr_f;
   wire [RASB-1:0] rsp_n = rollback ? rb_rsp : undo ? s_rsp
                         : a_v && call ? rsp + 1'b1 : a_v && a_kind == K_RET ? rsp - 1'b1 : rsp;
   assign rsp_nx = rsp_n;

   // ---- P: the reads, with the history as A leaves it ----
   wire [YB-1:0]   p_yi  = p_last[YB-1:0] ^ {{(YB-GHL){1'b0}}, ghr_n};
   always @(posedge clk) begin
      a_last <= p_last;
      a_fh   <= p_fh[GHL-1:0];
      a_fk   <= p_fk;
      a_b3   <= bim[p_last[BB-1:0]];
      a_ye   <= yc[p_yi];
      a_yi   <= p_yi;
      a_it   <= it[p_last[IB-1:0]];
      if (reset) begin ghr <= {GHL{1'b0}}; rsp <= {RASB{1'b0}}; end
      else begin ghr <= ghr_n; rsp <= rsp_n; end
      if (a_v) begin s_ghr <= ghr; s_rsp <= rsp; end
      if (a_v && call && !rollback && !undo) ras[rsp + 1'b1] <= a_fall;
   end

   // ---- the fill ----
   wire [2:0]      f_b = bim[f_a[BB-1:0]];
   assign f_tk = f_b[2];
   assign f_in = !f_b[2] && f_b[1:0] >= INC2;
   assign f_fo = f_b[2] && {1'b0, f_b[1:0]} >= FB3;

   // ---- training ----
   wire [VW-1:0]   r_h   = res_last[VW:1];
   reg  [31:0]     lfsr;                                  // x^32 + x^22 + x^2 + x + 1, 8 steps a cycle
   reg  [31:0]     lf_n;
   integer         ls;
   always @* begin
      lf_n = lfsr;
      for (ls = 0; ls < 8; ls = ls + 1) lf_n = {lf_n[30:0], lf_n[31] ^ lf_n[21] ^ lf_n[1] ^ lf_n[0]};
   end
   always @(posedge clk) lfsr <= reset ? 32'hACE1_2468 : lf_n;
   reg  [31:0]     k;                                     // a step past STRONG: probability k / 2^32
   reg  [KI-1:0]   k_t;
   wire [32:0]     k_up = {1'b0, k} + {1'b0, k >> KS} + 33'd1;
   reg             luck;                                  // this resolution may step (a random draw: a cycle old)
   always @(posedge clk) luck <= lfsr < k;
   wire [2:0]      r_b   = bim[r_h[BB-1:0]];
   wire [1:0]      r_c   = r_b[1:0];
   wire [2:0]      r_bn  = r_b[2] != res_taken ? (r_c == 2'd0 ? {res_taken, 2'd0} : {r_b[2], 2'd0})
                         : {r_b[2], r_c == 2'd0 ? 2'd1 : r_c == 2'd3 || !luck ? r_c : r_c + 2'd1};
   wire            r_hit = res_pdet[2];
   wire            r_in  = !r_hit && res_pdet[1:0] == 2'b00;                 // a branch inside a trace
   wire            r_fo  = !r_hit && res_pdet[1:0] == 2'b11;                 // ...followed to its target
   wire            r_yh  = res_pdet[PDW-RASB-GHL-1];
   wire [1:0]      r_yc  = res_pdet[PDW-RASB-GHL-2 -: 2];
   wire [YB-1:0]   r_yi  = res_pdet[4 +: YB];
   wire [1:0]      r_ycn = res_taken ? (r_yc == 2'b11 ? 2'b11 : r_yc + 2'b01) : (r_yc == 2'b00 ? 2'b00 : r_yc - 2'b01);
   always @(posedge clk) begin
      if (res_v && res_cbr) bim[r_h[BB-1:0]] <= r_bn;
      if (reset) begin
         k <= 32'h1000_0000;  k_t <= {KI{1'b0}};
      end else if (KA == 0) k <= k;
      else if (res_v && res_cbr && r_c == 2'd3 && r_b[2] != res_taken) k <= {1'b0, k[31:1]} | 32'd1;
      else if (res_v && res_cbr) begin
         k_t <= k_t + 1'b1;
         if (&k_t) k <= k_up[32] ? 32'hFFFF_FFFF : k_up[31:0];
      end
      if (res_v && res_cbr && r_hit) begin
         if (r_yh) yc[r_yi] <= {ytag(r_h), r_ycn};
         else if (res_pdet[1] != res_taken) yc[r_yi] <= {ytag(r_h), res_taken ? 2'b10 : 2'b01};
      end
      if (res_v && !res_cbr && !res_ret) it[r_h[IB-1:0]] <= res_tgt[VW:1];
      inv_v   <= !reset && res_v && res_cbr && ((r_in && res_taken && !(!r_bn[2] && r_bn[1:0] >= INC2))
                                             || (r_fo && !(r_bn[2] && {1'b0, r_bn[1:0]} >= FB3)));
      inv_row <= res_pdet[3 +: RB];
   end
endmodule
`default_nettype wire
