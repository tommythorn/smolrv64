// tb_ts_store: the trace store (ts_store.v) against an oracle walking a random trace graph.
//
// NT traces, keyed by start addresses crowded into NS sets (so ways are evicted); each has 1-8
// uops, two successors, and one in ten ends in a stop (the bench redirects after it). The branch
// direction is a function of the trace and an epoch that every random redirect advances, so the
// store's next-row predictions go stale and the confirm must restart them. Dispatch takes at random.
// A miss is served as the core will: drain the store, check the missed address is the next trace,
// fill it, deliver it from the fill side, and redirect to its successor with redir_link.
// Every half-row delivered is checked against the oracle: address, uops, count, first and last.
`timescale 1ns/1ps
module tb;
   localparam integer VW = 38, SB = 13, CW = 19, UW = 62, NU = 8, NT = 80, NS = 20;
   localparam integer UB = NU * UW;
   reg clk = 0, reset = 1;
   always #5 clk = !clk;

   reg              redir = 0, redir_link = 0, fw_en = 0, u_take = 0;
   reg              dir;
   reg  [VW-1:0]    redir_a = 0;
   reg  [575:0]     fw_data = 0;
   wire             ar_v, miss, u_v, u_first, u_last;
   wire [VW-1:0]    miss_a, u_a;
   wire [4*UW-1:0]  u_uops;
   wire [1:0]       u_n1;
   ts_store #(.SB(SB), .VW(VW), .CW(CW), .UW(UW), .NU(NU)) dut (
      .clk(clk), .reset(reset), .ctx(19'h1234),
      .redir(redir), .redir_a(redir_a), .redir_link(redir_link),
      .ar_v(ar_v), .dir(dir), .miss(miss), .miss_a(miss_a),
      .fw_en(fw_en), .fw_data(fw_data),
      .u_v(u_v), .u_uops(u_uops), .u_n1(u_n1), .u_first(u_first), .u_last(u_last), .u_a(u_a),
      .u_take(u_take));

   // ---- the trace graph ----
   reg [VW-1:0] A  [0:NT-1];
   integer      n  [0:NT-1], st [0:NT-1], sn [0:NT-1], stop [0:NT-1];
   reg [UW-1:0] uop[0:NT-1][0:NU-1];
   integer      id_of_u0 [reg [UW-1:0]];
   function automatic [63:0] mix(input [63:0] x);
      reg [63:0] z; z = x * 64'h9E3779B97F4A7C15; mix = z ^ (z >> 29) ^ (z << 17);
   endfunction
   function automatic integer dirf(input integer t, input integer e);
      reg [63:0] h; h = mix({32'(t), 32'(e)}); dirf = int'(h[40]);
   endfunction
   function automatic integer nxt(input integer t, input integer e);
      nxt = dirf(t, e) ? st[t] : sn[t];
   endfunction
   function automatic [575:0] row_of(input integer t);
      reg [575:0] r; integer j;
      r = 576'd0;
      for (j = 0; j < NU; j = j + 1) if (j < n[t]) r[j*UW +: UW] = uop[t][j];
      r[UB+2:UB] = 3'(n[t] - 1);
      r[UB+3]    = stop[t] != 0;
      r[UB+4 +: VW]    = A[st[t]];
      r[UB+4+VW +: VW] = A[sn[t]];
      row_of = r;
   endfunction
   integer t, j;
   reg [63:0] h;
   reg [SB-1:0] pool [0:NS-1];
   initial begin
      for (t = 0; t < NS; t = t + 1) pool[t] = SB'(mix(64'(t + 1000)));
      for (t = 0; t < NT; t = t + 1) begin
         h = mix(64'(t + 7));
         // set_of(A) = A[SB-1:0] ^ A[2SB-1:SB]: choose the tag, then the low bits that land in the pool
         A[t][VW-1:SB]  = h[VW-SB-1:0];
         A[t][SB-1:0]   = pool[t % NS] ^ A[t][2*SB-1:SB];
         n[t]    = int'(h[50:48]) + 1;
         stop[t] = (h[59:56] == 0) ? 1 : 0;
         st[t]   = int'(mix(h)       % NT);
         sn[t]   = int'(mix(h + 1)   % NT);
         for (j = 0; j < NU; j = j + 1) uop[t][j] = UW'(mix(h + 64'(j) * 977));
         id_of_u0[uop[t][0]] = t;
      end
   end

   // ---- the direction the store asks for: identify the arriving row by its first uop ----
   integer epoch = 0;
   always @* begin
      dir = 0;
      if (ar_v && id_of_u0.exists(dut.q[UW-1:0])) dir = dirf(id_of_u0[dut.q[UW-1:0]], epoch) != 0;
   end

   // ---- the oracle and the bench's own sequencing ----
   integer cur_t, half;            // the trace and half expected next
   integer cyc = 0, quiet = 0, traces = 0, halves = 0, misses = 0, redirs = 0, squashes = 0, restarts = 0;
   integer state = 0;              // 0 running, 1 a miss: draining, 2 filled: redirect next, 3 a stop: redirect next
   reg [VW-1:0] pend_a;
   integer      pend_link, pend_t, rnd;
   task automatic fail(input string s);
      $display("TS-TB FAIL at cycle %0d: %s (trace %0d half %0d)", cyc, s, cur_t, half); $finish;
   endtask
   task automatic advance();       // cur_t's last half has been delivered
      traces = traces + 1;
      if (stop[cur_t] != 0) begin
         state = 3; pend_t = int'(mix(64'(cur_t * 31 + epoch)) % NT); pend_link = 0;
      end else cur_t = nxt(cur_t, epoch);
      half = 0;
   endtask

   initial begin
      cur_t = 0; half = 0;
      repeat (4) @(posedge clk);
      reset <= 0;
      @(posedge clk);
      redir <= 1; redir_a <= A[0]; redir_link <= 0;
      @(posedge clk); redir <= 0;
      while (traces < 200000) begin
         @(negedge clk);
         cyc = cyc + 1;
         redir = 0; redir_link = 0; fw_en = 0; u_take = 0;
         rnd = int'($urandom & 32'h7fffffff);
         if (dut.squash) squashes = squashes + 1;
         if (dut.restart) restarts = restarts + 1;
         if (miss) begin
            if (state != 0) fail("a miss while the bench is not running");
            misses = misses + 1; state = 1; pend_a = miss_a;
         end
         if (state == 1 && !u_v) begin
            // drained: the miss must be for the trace the oracle expects next
            if (pend_a != A[cur_t]) fail($sformatf("missed %h, expected %h", pend_a, A[cur_t]));
            if (half != 0) fail("a miss in the middle of a trace");
            fw_en = 1; fw_data = row_of(cur_t);
            // the fill side delivers the trace itself
            advance();
            if (state != 3) begin state = 2; pend_t = cur_t; pend_link = 1; end
            else pend_link = 0;
         end else if ((state == 2 || state == 3) && !u_v) begin
            redir = 1; redir_a = A[pend_t]; redir_link = pend_link != 0;
            cur_t = pend_t; half = 0; state = 0; redirs = redirs + 1;
         end else if (state == 0 && rnd % 700 == 0) begin
            // a random redirect (a mispredict the store never saw): a new epoch, a random trace
            epoch = epoch + 1;
            cur_t = rnd % NT; half = 0;
            redir = 1; redir_a = A[cur_t]; redir_link = 0; redirs = redirs + 1;
         end else if (u_v && (rnd % 10) < 7) begin
            u_take = 1;
            if (u_a != A[cur_t]) fail($sformatf("address %h, expected %h", u_a, A[cur_t]));
            if (u_first != (half == 0)) fail("first");
            if (u_last != (n[cur_t] <= 4 * (half + 1))) fail("last");
            if (int'(u_n1) + 1 != ((n[cur_t] - 4 * half) > 4 ? 4 : n[cur_t] - 4 * half)) fail("count");
            for (j = 0; j <= int'(u_n1); j = j + 1)
               if (u_uops[j*UW +: UW] != uop[cur_t][4*half + j]) fail($sformatf("uop %0d", 4*half + j));
            halves = halves + 1;
            if (u_last) advance(); else half = half + 1;
         end
         quiet = u_take || fw_en || redir ? 0 : quiet + 1;
         if (quiet > 2000) fail("no progress for 2000 cycles");
      end
      $display("TS-TB PASS: %0d traces (%0d halves) in %0d cycles; %0d misses, %0d redirects, %0d confirm squashes, %0d restarts",
               traces, halves, cyc, misses, redirs, squashes, restarts);
      $finish;
   end
endmodule
