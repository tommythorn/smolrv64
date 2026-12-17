// tb_ts_store: the trace store (ts_store.v) against an oracle walking a random trace graph.
//
// NP traces at random start addresses, in a store of 2^RB rows (RB=5 by default: 32 rows for the traces
// and their companions, so ways are evicted all the time; run-ts-tb.sh also runs the shipping 14). Each has 1-8 uops
// and ends in a JAL (its successor is the row's target), a conditional branch (taken: the target; not
// taken: the fall-through, where a companion trace starts) or an indirect jump (the predictor's
// target). The bench is the row predictor: it answers each arriving row from the oracle, and the
// direction and the indirect target are a function of the trace and an epoch that every random
// redirect advances, so the store's next-row predictions go stale and the confirm must restart them.
// A miss is served as the core will: drain the store, check the missed address is the next trace,
// fill it; the store looks it up again and delivers it. A redirect may meet the fill's write (the
// core's redirect kills a fill already writing), to a trace whose index in the filled way is the
// fill's, whose entry the write may be taking. Random drops of a delivered trace's row and
// rare scrubs make more misses. Dispatch takes at random.
// Every bundle delivered is checked against the oracle: address, uops, count, first and last; a first
// half is taken to uop 4 when uop 3's end bit is set (random here), and the last carries the row's
// prediction (taken, target, details).
`timescale 1ns/1ps
module tb #(parameter integer RB = 5);
   localparam integer VW = 38, CW = 12, UW = 46, NU = 8, NP = 60, PDW = 32, IB = RB - 2;
   localparam integer NT = 2 * NP;                        // the pool, and the companions at fall-throughs
   localparam integer UB = NU * UW;
   localparam [2:0]   K_BR = 3'd1, K_JAL = 3'd2, K_JALR = 3'd4;
   reg clk = 0, reset = 1;
   always #5 clk = !clk;

   reg              redir = 0, fw_en = 0, u_take = 0, scrub = 0, inv_v = 0;
   reg  [RB-1:0]    inv_row = 0;
   reg              a_tk;
   reg  [VW-1:0]    a_tgt;
   reg  [PDW-1:0]   a_pdet;
   reg  [10:0]      a_ghr;
   wire [4*11-1:0]  u_ghr;
   wire             err;
   reg  [VW-1:0]    redir_a = 0;
   reg  [UB+4+2*VW-1:0] fw_data = 0;
   wire             ar_v, undo, miss, u_v, u_first, u_last, u_tk;
   wire [2:0]       a_kind;
   wire [VW-1:0]    miss_a, u_a, a_fall, p_last, u_tgt;
   wire [10:0]      p_fh;                                 // the row's followed transfers (ts_pred's history)
   wire [2:0]       p_fk;
   wire [4*UW-1:0]  u_uops;
   wire [1:0]       u_n1;
   wire [RB-1:0]    u_row;
   wire [PDW-1:0]   u_pdet;
   ts_store #(.RB(RB), .VW(VW), .CW(CW), .UW(UW), .NU(NU), .PDW(PDW)) dut (
      .clk(clk), .reset(reset), .ctx(12'h5a3), .scrub(scrub),
      .redir(redir), .redir_a(redir_a), .redir_link(1'b0),
      .p_last(p_last), .p_fh(p_fh), .p_fk(p_fk), .ar_v(ar_v), .a_kind(a_kind), .a_fall(a_fall), .a_tk(a_tk), .a_tgt(a_tgt), .a_pdet(a_pdet), .a_ghr(a_ghr),
      .undo(undo), .ras_sp(3'd0), .inv_v(inv_v), .inv_row(inv_row), .miss(miss), .miss_a(miss_a),
      .fw_en(fw_en), .fw_data(fw_data),
      .u_v(u_v), .u_uops(u_uops), .u_n1(u_n1), .u_first(u_first), .u_last(u_last), .u_a(u_a), .u_row(u_row),
      .u_tk(u_tk), .u_tgt(u_tgt), .u_pdet(u_pdet), .u_ghr(u_ghr), .u_take(u_take), .err(err));

   // ---- the trace graph ----
   reg [VW-1:0] A  [0:NT-1];
   integer      n  [0:NT-1], st [0:NT-1], sn [0:NT-1];
   reg [2:0]    kd [0:NT-1];
   reg [UW-1:0] uop[0:NT-1][0:NU-1];
   integer      id_of_a [reg [VW-1:0]];
   function automatic [63:0] mix(input [63:0] x);
      reg [63:0] z; z = x * 64'h9E3779B97F4A7C15; mix = z ^ (z >> 29) ^ (z << 17);
   endfunction
   function automatic integer dirf(input integer t, input integer e);
      reg [63:0] h; h = mix({32'(t), 32'(e)}); dirf = int'(h[40]);
   endfunction
   function automatic integer indf(input integer t, input integer e);   // an indirect jump's target
      indf = int'(mix({32'(t), 32'(e + 99)}) % NP);
   endfunction
   function automatic [VW-1:0] fall_of(input integer t);  // the last instruction's fall-through
      reg [UW-1:0] u; u = uop[t][n[t] - 1];
      fall_of = {A[t][VW-1:11], u[41:31]} + (u[30] ? 1 : 2);
   endfunction
   function automatic integer nxt(input integer t, input integer e);
      nxt = kd[t] == K_JAL ? st[t] : kd[t] == K_BR ? (dirf(t, e) ? st[t] : sn[t]) : indf(t, e);
   endfunction
   function automatic [PDW-1:0] pdet_of(input integer t, input integer e);
      pdet_of = PDW'(mix({32'(t), 32'(e + 7)}));
   endfunction
   function automatic [10:0] ghr_of(input integer t, input integer e);
      ghr_of = 11'(mix({32'(t), 32'(e + 13)}));
   endfunction
   // uop j's path history: the row's, shifted once for each followed transfer before it and XORed
   // with its page offset (ts_pred's history step)
   function automatic [10:0] uh_of(input integer t, input integer e, input integer j);
      reg [10:0] h; integer k, q;
      h = 11'd0; k = 0;
      for (q = 0; q < j; q = q + 1)
         if (q < n[t] - 1 && uop[t][q][42]) begin h = {h[9:0], 1'b0} ^ uop[t][q][41:31]; k = k + 1; end
      uh_of = (ghr_of(t, e) << k) ^ h;
   endfunction
   function automatic [UB+4+2*VW-1:0] row_of(input integer t);
      reg [UB+4+2*VW-1:0] r; integer j;
      r = '0;
      for (j = 0; j < NU; j = j + 1) if (j < n[t]) r[j*UW +: UW] = uop[t][j];
      r[UB+2:UB] = 3'(n[t] - 1);
      r[UB+4 +: VW]    = A[st[t]];
      r[UB+4+VW +: VW] = A[t];
      row_of = r;
   endfunction
   integer t, j, c, rj;
   reg [63:0] h;
   // way w's index of A, written out again from the store's description
   function automatic [IB-1:0] ixf(input integer w, input [VW-1:0] a);
      reg [IB-1:0] y, z; integer ry, rz;
      y = a[2*IB-1:IB]; z = a[3*IB-1:2*IB]; ry = (3 * w) % IB; rz = (5 * w + 1) % IB;
      ixf = a[IB-1:0] ^ IB'((y << ry) | (y >> (IB - ry))) ^ IB'((z << rz) | (z >> (IB - rz)));
   endfunction
   initial begin
      for (t = 0; t < NT; t = t + 1) begin
         h = mix(64'(t + 7));
         if (t < NP) begin
            A[t] = h[VW-1:0];
            kd[t] = h[61:60] == 0 ? K_JAL : h[61:60] == 1 ? K_JALR : K_BR;
         end else kd[t] = K_JAL;                           // a companion jumps back into the pool
         n[t]  = int'(h[50:48]) + 1;
         st[t] = int'(mix(h) % NP);
         for (j = 0; j < NU; j = j + 1) uop[t][j] = UW'(mix(h + 64'(j) * 977));
         uop[t][n[t] - 1][45:43] = kd[t];
         uop[t][n[t] - 1][41:31] = 11'(mix(h + 5) % 2000);  // the last instruction, inside its page
      end
      // a branch's companion starts at its fall-through; any other's somewhere of its own
      for (t = 0; t < NP; t = t + 1) begin
         c = NP + t;
         if (kd[t] == K_BR) A[c] = fall_of(t);
         else begin h = mix(64'(t + 555)); A[c] = {h[VW-1:12], 12'(t)}; end
         sn[t] = c;
      end
      for (t = 0; t < NT; t = t + 1) begin
         if (id_of_a.exists(A[t])) $fatal(1, "tb: two traces at %h", A[t]);
         id_of_a[A[t]] = t;
      end
   end

   // ---- the predictor: identify the arriving row by its own address ----
   integer epoch = 0;
   reg [VW-1:0] qa;
   always @* begin
      qa = dut.q[UB+4+VW +: VW];
      a_tk = 0; a_tgt = 0; a_pdet = 0; a_ghr = 0;
      if (id_of_a.exists(qa)) begin
         a_tk   = dirf(id_of_a[qa], epoch) != 0;
         a_tgt  = A[indf(id_of_a[qa], epoch)];
         a_pdet = pdet_of(id_of_a[qa], epoch);
         a_ghr  = ghr_of(id_of_a[qa], epoch);
      end
   end
   always @(posedge clk) if (!reset && ar_v) begin
      if (!id_of_a.exists(qa)) $fatal(1, "tb: a row of no trace arrived (%h)", qa);
      if (a_kind != kd[id_of_a[qa]]) $fatal(1, "tb: kind %0d, expected %0d", a_kind, kd[id_of_a[qa]]);
      if (a_fall != fall_of(id_of_a[qa])) $fatal(1, "tb: fall-through %h, expected %h", a_fall, fall_of(id_of_a[qa]));
   end

   // ---- the oracle and the bench's own sequencing ----
   integer cur_t, half;            // the trace and half expected next
   integer cyc = 0, quiet = 0, traces = 0, halves = 0, misses = 0, redirs = 0, squashes = 0, restarts = 0;
   integer undos = 0, drops = 0, scrubs = 0, races = 0;
   integer state = 0;              // 0 running, 1 a miss: draining
   reg [VW-1:0] pend_a;
   integer      rnd, nx, be;
   task automatic fail(input string s);
      $display("TS-TB FAIL at cycle %0d: %s (trace %0d half %0d)", cyc, s, cur_t, half); $finish;
   endtask

   initial begin
      cur_t = 0; half = 0;
      repeat (4) @(posedge clk);
      reset <= 0;
      @(posedge clk);
      redir <= 1; redir_a <= A[0];
      @(posedge clk); redir <= 0;
      while (traces < 200000) begin
         @(negedge clk);
         cyc = cyc + 1;
         redir = 0; fw_en = 0; u_take = 0; scrub = 0; inv_v = 0;
         rnd = int'($urandom & 32'h7fffffff);
         if (dut.squash) squashes = squashes + 1;
         if (dut.restart) restarts = restarts + 1;
         if (undo) undos = undos + 1;
         if (err) fail("the store's own address check");
         if (miss) begin
            if (state != 0) fail("a miss while the bench is not running");
            misses = misses + 1; state = 1; pend_a = miss_a;
         end
         if (state == 1 && !u_v) begin
            // drained: the miss must be for the trace the oracle expects next
            if (pend_a != A[cur_t]) fail($sformatf("missed %h, expected %h", pend_a, A[cur_t]));
            if (half != 0) fail("a miss in the middle of a trace");
            fw_en = 1; fw_data = row_of(cur_t); state = 0;
            if (rnd % 4 == 0) begin
               // a trace whose entry in the filled way is the one the fill writes, if there is one
               nx = rnd / 4 % NT;
               for (rj = 0; rj < NT; rj = rj + 1)
                  if (ixf(int'(dut.mp_way), A[(rj + rnd / 4) % NT]) == dut.mp_ix) nx = (rj + rnd / 4) % NT;
               epoch = epoch + 1; cur_t = nx; half = 0;
               redir = 1; redir_a = A[cur_t]; redirs = redirs + 1; races = races + 1;
            end
         end else if (state == 0 && !dut.scr && rnd % 40000 == 0) begin
            // the epoch wraps: the core's flush comes with a restart
            scrub = 1; scrubs = scrubs + 1;
            epoch = epoch + 1; cur_t = rnd % NT; half = 0;
            redir = 1; redir_a = A[cur_t]; redirs = redirs + 1;
         end else if (state == 0 && rnd % 700 == 1) begin
            // a random redirect (a mispredict the store never saw): a new epoch, a random trace
            epoch = epoch + 1;
            cur_t = rnd % NT; half = 0;
            redir = 1; redir_a = A[cur_t]; redirs = redirs + 1;
         end else if (u_v && (rnd % 10) < 7) begin
            u_take = 1;
            // the bundle: uops 0-3 or 4-7, to the row's last
            be = half + 3 < n[cur_t] - 1 ? half + 3 : n[cur_t] - 1;
            if (u_a != A[cur_t]) fail($sformatf("address %h, expected %h", u_a, A[cur_t]));
            if (u_first != (half == 0)) fail("first");
            if (u_last != (be == n[cur_t] - 1)) fail("last");
            if (int'(u_n1) != be - half) fail($sformatf("count %0d, expected %0d", u_n1 + 1, be - half + 1));
            for (j = 0; j <= int'(u_n1); j = j + 1)
               if (u_uops[j*UW +: UW] != uop[cur_t][half + j]) fail($sformatf("uop %0d", half + j));
            for (j = 0; j <= int'(u_n1); j = j + 1)
               if (u_ghr[j*11 +: 11] != uh_of(cur_t, epoch, half + j)) fail($sformatf("uop %0d's history", half + j));
            if (!u_last && u_tk != uop[cur_t][be][42]) fail("a bundle's end: taken");
            if (!u_last && u_tk && u_tgt != {A[cur_t][VW-1:11], uop[cur_t][be + 1][41:31]}) fail("a bundle's end: target");
            halves = halves + 1;
            if (!u_last) half = be + 1;
            else begin
               nx = nxt(cur_t, epoch);
               if (u_tgt != A[nx]) fail($sformatf("successor %h, expected %h", u_tgt, A[nx]));
               if (u_tk != (A[nx] != fall_of(cur_t))) fail("taken");
               if (u_pdet != pdet_of(cur_t, epoch)) fail("details");
               if (rnd % 300 == 2) begin inv_v = 1; inv_row = u_row; drops = drops + 1; end
               traces = traces + 1; cur_t = nx; half = 0;
            end
         end
         quiet = u_take || fw_en || redir || dut.scr ? 0 : quiet + 1;
         if (quiet > 2000) fail("no progress for 2000 cycles");
      end
      $display("TS-TB PASS: %0d traces (%0d bundles) in %0d cycles; %0d misses, %0d redirects, %0d confirm squashes (%0d undone), %0d restarts, %0d drops, %0d scrubs, %0d redirects at a fill",
               traces, halves, cyc, misses, redirs, squashes, undos, restarts, drops, scrubs, races);
      $finish;
   end
endmodule
