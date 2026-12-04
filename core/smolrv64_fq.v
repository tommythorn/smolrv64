`default_nettype none
// AN F-SIDE DISPATCH STAGE (the F stage's, smolrv64_core's F2's): FQ ops in program order between the
// dispatch group and a scheduler. A head register, the one the scheduler fills from, and behind it a
// FIFO of FQ-1 in distributed RAM (one write a bank, one read; nothing moves but the pointers). At
// FQ = 1 it is a one-deep stage, which the credits keep from ever waiting; at 8 it holds a burst of
// ops while dispatch goes on, and the head waits for the scheduler's room (ready).
//
// The group's ops for this stage, any number (s_t), each ranked by its program position among them:
// the first goes into the head when the head is free this cycle and nothing waits behind it; the
// rest, and all of them otherwise, go behind the ops that wait, in program order: op k at the tail
// plus its rank (less the one the head took). An op's payload is what its scheduler's port reads of
// it; its sources (FNS of them, an unused one p0 and ready), their readiness and its ROB slot are
// flops (every entry's sources watch the wakes, the kill reads every ROB slot).
//
// THE WAKES ARE A CYCLE OLD: a registered copy of the F-side wake ports (wk_v, wk_p) that the FIFO's
// entries and the head compare against, so the stage adds no load to the live buses or the pending
// table; the head's own live snoop is the one same-cycle compare. An entry takes the readiness it had
// at dispatch (every writeback up to that cycle; an unused source counts as ready) and ORs in each
// cycle the registered copy's match of its sources, so it holds every writeback up to two cycles
// back; the cycle it becomes the head it adds the copy's match (one cycle back). The head adds the
// copy's match of its own sources to what it hands the scheduler (h_r), ORs both matches into its
// readiness every cycle it stays, and the op the scheduler takes is caught by its fill's own hit:
// the same readiness, in every cycle, as reading the pending table (h1_ps, h1_tr: asserted).
//
// THE KILL: a dead op is the youngest of the stage's (everything younger than the restart dies), so
// the dead ones are the head-or-FIFO's suffix and nothing is dispatched while it is in force.
module smolrv64_fq
  #(parameter integer FQ    = 8,
    parameter integer IW    = 4,             // the group's slots
    parameter integer PB    = 2,             // a slot's program position's bits
    parameter integer FNS   = 5,             // an op's sources
    parameter integer PBITS = 10,
    parameter integer ROBB  = 8,
    parameter integer FPW   = 32,            // its payload
    parameter integer NWQ   = 2,             // the F-side wake ports
    parameter integer FQB   = $clog2(FQ + 1))
   (input  wire                    clk, reset, redirect,
    input  wire                    kd_v,              // the kill (smolrv64_kill.vh)
    input  wire [ROBB-1:0]         kh, kb,
    input  wire [IW-1:0]           s_t,               // slot k's op comes here this cycle
    input  wire [IW*PB-1:0]        s_pos,             // the slots' program positions in the group
    input  wire [IW*ROBB-1:0]      s_rob,
    input  wire [IW*FNS*PBITS-1:0] s_ps,
    input  wire [IW*FNS-1:0]       s_r,               // ...their readiness, the dispatch cycle's wakes folded in
    input  wire [IW*FPW-1:0]       s_pl,
    input  wire [NWQ-1:0]          wk_v,              // the live wakes
    input  wire [NWQ*PBITS-1:0]    wk_p,
    input  wire                    ready,             // the scheduler has room for the head
    output reg                     hv,                // the head
    output reg  [ROBB-1:0]         h_rob,
    output reg  [FNS*PBITS-1:0]    h_ps,
    output wire [FNS-1:0]          h_r,               // ...its readiness, as the scheduler takes it
    output reg  [FPW-1:0]          h_pl,
    output wire                    mv,                // the head moves into the scheduler
    output wire [FQB-1:0]          n,                 // the ops held
    output wire [FNS*PBITS-1:0]    h1_ps,             // the next head's sources...
    input  wire [FNS-1:0]          h1_tr,             // ...and the pending table's readiness of them
    output wire                    dk);               // a dead op is held (the release's check)
`include "smolrv64_kill.vh"
   function automatic dead(input [ROBB-1:0] x);
      dead = kdead(kd_v, kh, kb, x);
   endfunction
   localparam integer FSQN = (FQ > 1) ? FQ - 1 : 1, FSQB = (FSQN > 1) ? $clog2(FSQN) : 1;
   localparam integer FBN  = 1 << $clog2(IW);         // the banks: next_pow2(IW)
   localparam integer CW   = FSQB + 1;                // the op counts' bits
   initial if ((1 << CW) <= IW) $fatal(1, "smolrv64_fq %m: the op counts cannot hold a group's %0d", IW);
   reg  [FNS-1:0]       h_rr;                         // the head's readiness
   reg  [ROBB-1:0]      fsq_rob [0:(1<<FSQB)-1];
   reg  [FNS*PBITS-1:0] fsq_ps  [0:(1<<FSQB)-1];
   reg  [FNS-1:0]       fsq_r   [0:(1<<FSQB)-1];
   reg  [FSQB-1:0]      fsq_hd, fsq_tl;
   reg  [FSQB:0]        fsq_n;
   wire [FPW-1:0]       fsq_o;                        // the FIFO's oldest, the next head
   initial begin hv = 1'b0; fsq_hd = {FSQB{1'b0}}; fsq_tl = {FSQB{1'b0}}; fsq_n = {(FSQB+1){1'b0}}; end
   assign n  = {{(FQB-1){1'b0}}, hv} + {{(FQB-FSQB-1){1'b0}}, fsq_n};
   assign mv = hv & ready;

   // the ranks, and the group's first op (the one the head may take)
   reg  [CW-1:0]        rk [0:IW-1];
   reg  [CW-1:0]        n_t;
   reg  [ROBB-1:0]      i_rob;
   reg  [FNS*PBITS-1:0] i_ps;
   reg  [FNS-1:0]       i_r;
   reg  [FPW-1:0]       i_pl;
   integer              k, j;
   always @* begin
      n_t = {CW{1'b0}};
      i_rob = s_rob[0 +: ROBB];  i_ps = s_ps[0 +: FNS*PBITS];  i_r = s_r[0 +: FNS];  i_pl = s_pl[0 +: FPW];
      for (k = 0; k < IW; k = k + 1) begin
         n_t = n_t + {{(CW-1){1'b0}}, s_t[k]};
         rk[k] = {CW{1'b0}};
         for (j = 0; j < IW; j = j + 1)
            if (s_t[j] & (s_pos[j*PB +: PB] < s_pos[k*PB +: PB])) rk[k] = rk[k] + 1'b1;
         if (s_t[k] & (rk[k] == {CW{1'b0}})) begin
            i_rob = s_rob[k*ROBB +: ROBB];  i_ps = s_ps[k*FNS*PBITS +: FNS*PBITS];  i_r = s_r[k*FNS +: FNS];
            i_pl = s_pl[k*FPW +: FPW];
         end
      end
   end

   // the wakes: registered, and the head's live snoop
   reg  [NWQ-1:0]       wkv_q;
   reg  [NWQ*PBITS-1:0] wkp_q;
   initial wkv_q = {NWQ{1'b0}};
   always @(posedge clk) begin wkv_q <= reset ? {NWQ{1'b0}} : wk_v;  wkp_q <= wk_p; end
   function automatic [FNS-1:0] wkq;                  // which of an op's sources a wake named last cycle
      input [FNS*PBITS-1:0] ps;
      integer a, b;
      begin
         wkq = {FNS{1'b0}};
         for (b = 0; b < FNS; b = b + 1)
            for (a = 0; a < NWQ; a = a + 1)
               if (wkv_q[a] & (wkp_q[a*PBITS +: PBITS] == ps[b*PBITS +: PBITS])) wkq[b] = 1'b1;
      end
   endfunction
   reg  [FNS-1:0] snp;                                // ...and this cycle
   integer        sa, sb;
   always @* begin
      snp = {FNS{1'b0}};
      for (sb = 0; sb < FNS; sb = sb + 1)
         for (sa = 0; sa < NWQ; sa = sa + 1)
            if (wk_v[sa] & (wk_p[sa*PBITS +: PBITS] == h_ps[sb*PBITS +: PBITS])) snp[sb] = 1'b1;
   end
   wire [FNS-1:0] wkh = wkq(h_ps);
   assign h_r = h_rr | wkh;
   wire [FNS-1:0] fsq_hr  = fsq_r[fsq_hd] | wkq(fsq_ps[fsq_hd]);   // the next head's readiness
   assign h1_ps = fsq_ps[fsq_hd];
   wire       fsq_any = (fsq_n != {(FSQB+1){1'b0}});
   wire       hd_free = ~hv | mv;                     // the head is empty or leaves this cycle
   wire       hd_ft   = hd_free & fsq_any;            // the FIFO's oldest becomes the head
   wire       push_hd = (|s_t) & hd_free & ~fsq_any;  // ...or the group's first op does
   wire [CW-1:0] n_ft = n_t - {{(CW-1){1'b0}}, push_hd};        // the ops the FIFO takes
   reg  [IW-1:0]   ft_v;                              // slot k's op goes into the FIFO...
   reg  [FSQB-1:0] ft_ix [0:IW-1];                    // ...at this entry
   reg  [CW-1:0]   ft_off;
   always @* for (k = 0; k < IW; k = k + 1) begin
      ft_v[k]  = s_t[k] & ~(push_hd & (rk[k] == {CW{1'b0}}));
      ft_off   = rk[k] - {{(CW-1){1'b0}}, push_hd};
      ft_ix[k] = fsq_tl + ft_off[FSQB-1:0];
   end
   reg  [FSQN-1:0] fsq_dead;
   reg  [FSQB:0]   fsq_alive;                         // the FIFO's ops before the first dead one
   integer        q;
   always @* begin
      fsq_alive = fsq_n;
      for (q = FSQN - 1; q >= 0; q = q - 1) begin
         fsq_dead[q] = (q < fsq_n) & dead(fsq_rob[fsq_hd + q[FSQB-1:0]]);
         if (fsq_dead[q]) fsq_alive = q[FSQB:0];
      end
   end
   wire       fsq_kill = |fsq_dead;
   assign dk = fsq_kill | (hv & dead(h_rob));
   always @(posedge clk) begin
      if (reset) begin
         hv <= 1'b0;  fsq_n <= {(FSQB+1){1'b0}};  fsq_hd <= {FSQB{1'b0}};  fsq_tl <= {FSQB{1'b0}};
      end else begin
         if (hd_ft) begin
            hv <= 1'b1;  h_rob <= fsq_rob[fsq_hd];  h_ps <= fsq_ps[fsq_hd];  h_rr <= fsq_hr;  h_pl <= fsq_o;
         end else if (push_hd) begin
            hv <= 1'b1;  h_rob <= i_rob;  h_ps <= i_ps;  h_rr <= i_r;  h_pl <= i_pl;
         end else if (mv) hv <= 1'b0;
         else if (hv) h_rr <= h_rr | snp | wkh;
         for (k = 0; k < IW; k = k + 1) if (ft_v[k]) fsq_rob[ft_ix[k]] <= s_rob[k*ROBB +: ROBB];
         fsq_tl <= fsq_tl + n_ft[FSQB-1:0];
         if (hd_ft) fsq_hd <= fsq_hd + 1'b1;
         fsq_n <= fsq_n + n_ft[FSQB:0] - {{FSQB{1'b0}}, hd_ft};
         // the kill, after the arms above: the head (if it stays) and the FIFO's dead suffix
         if (hv & ~mv & dead(h_rob)) hv <= 1'b0;
         if (fsq_kill) begin
            // the next head was dead: it is not taken, and the FIFO empties back to it
            if (hd_ft & (fsq_alive == {(FSQB+1){1'b0}})) begin hv <= 1'b0;  fsq_hd <= fsq_hd; end
            fsq_n  <= fsq_alive - {{FSQB{1'b0}}, hd_ft & (fsq_alive != {(FSQB+1){1'b0}})};
            fsq_tl <= fsq_hd + fsq_alive[FSQB-1:0];
         end
         // Flush LAST (rule I11: redirect never gates an enable; flush arm wins on order). Both
         // pointers restart together, whatever the arms above did to them.
         if (redirect) begin
            hv <= 1'b0;  fsq_n <= {(FSQB+1){1'b0}};  fsq_hd <= {FSQB{1'b0}};  fsq_tl <= {FSQB{1'b0}};
         end
      end
   end
   // the banks: a group's ops take consecutive entries, so each bank takes at most one of them
   wire [IW*FSQB-1:0] ft_wp;
   genvar gb;
   generate for (gb = 0; gb < IW; gb = gb + 1) begin: fw
      assign ft_wp[gb*FSQB +: FSQB] = ft_ix[gb];
   end endgenerate
   smolrv64_bankq #(.W(FPW), .DEPTH(1 << FSQB), .NW(IW), .NR(1), .NB(FBN), .PICK(1), .AB(FSQB), .WLATE(1)) u_fsq
     (.clk(clk), .reset(reset), .wv(ft_v), .wp(ft_wp), .wd(s_pl), .rp(fsq_hd), .ro({$clog2(FBN){1'b0}}), .rd(fsq_o));
   // every entry's sources against the registered wakes, then the pushed entries' dispatch state
   integer e;
   always @(posedge clk) begin
      for (e = 0; e < (1 << FSQB); e = e + 1) fsq_r[e] <= fsq_r[e] | wkq(fsq_ps[e]);
      for (e = 0; e < IW; e = e + 1)
         if (ft_v[e]) begin fsq_ps[ft_ix[e]] <= s_ps[e*FNS*PBITS +: FNS*PBITS];  fsq_r[ft_ix[e]] <= s_r[e*FNS +: FNS]; end
   end
   always @(posedge clk) if (!reset) begin
      if (hv)
         for (e = 0; e < FNS; e = e + 1)
            if (~h_rr[e] & ~h_ps[e*PBITS + PBITS - 1])
               $fatal(1, "smolrv64_fq %m: the head waits on p%h, not an F-side register", h_ps[e*PBITS +: PBITS]);
      if ({1'b0, fsq_n} + {1'b0, n_ft[FSQB:0]} > {1'b0, FSQN[FSQB:0]} + {{(FSQB+1){1'b0}}, hd_ft})
         $fatal(1, "smolrv64_fq %m: %0d ops dispatch into the FIFO holding %0d of %0d: the credits are wrong", n_ft, fsq_n, FSQN);
      for (e = 0; e < IW; e = e + 1)
         if (s_t[e] & (rk[e] >= n_t))
            $fatal(1, "smolrv64_fq %m: op %0d's rank %0d is not below the group's %0d", e, rk[e], n_t);
      if ((|s_t) & dk)
         $fatal(1, "smolrv64_fq %m: an op dispatches while the stage holds a dead op (head %b, FIFO %b)",
                hv & dead(h_rob), fsq_dead);
      if (fsq_any & ~hv)
         $fatal(1, "smolrv64_fq %m: %0d ops wait behind an empty head", fsq_n);
      if ((fsq_tl - fsq_hd) != fsq_n[FSQB-1:0])
         $fatal(1, "smolrv64_fq %m: the FIFO's pointers (head %0d, tail %0d) disagree with its count %0d", fsq_hd, fsq_tl, fsq_n);
      // a source the table calls ready must be ready by the snoop when its op becomes the head, or
      // the op would wait for a wake already gone
      if (hd_ft & (|(h1_tr & ~fsq_hr)))
         $fatal(1, "smolrv64_fq %m: the next head (rob %0d, sources %h) missed a wake: table %b, snoop %b",
                fsq_rob[fsq_hd], fsq_ps[fsq_hd], h1_tr, fsq_hr);
      if ((FQ == 1) & hv & ~ready)
         $fatal(1, "smolrv64_fq %m: a one-deep stage waits for its scheduler: the credits are wrong");
   end
endmodule
`default_nettype wire
