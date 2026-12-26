// tb_ts_fill: the trace store's fill side (ts_fill.v) against an oracle over a random program.
//
// The program mixes addi, c.addi, beq, jal and a return (jalr x0, 0(x1)) across a page boundary, so
// instructions straddle chunks and traces end at the page. Branches and jumps target instruction
// starts; the bimodal direction is a hash of the branch's last halfword, and so is whether a not-taken
// one may sit inside the trace and a taken one be followed (as a jal is) to a target in its page. Translations are refused at
// random; in some starts the second page faults, at random cycles, as walks complete. Chunks come
// back in order after a random delay, one at a time, and after a kill as garbage. Each start builds
// one row, checked against the oracle's trace: the count, each uop's instruction, kind, RVC bit, page
// offset and last bit, the taken successor (but an indirect jump's) and the row's own address; or, when the first
// instruction faults, the fault op (its address, fault_hi) with the iMMU held at the faulting
// halfword. Random kills interrupt builds. The second page begins to fault only with a kill, but it may
// stop faulting while the fault op waits (a store has made its entry valid): the row is then due after
// all. The next start comes 0-13 cycles after a row, so the fill runs ahead; nothing of that may show
// before it.
`timescale 1ns/1ps
module tb;
   localparam integer VW = 38, UW = 46, NU = 8, UB = NU * UW;
   localparam integer NI = 1400;                     // instructions
   localparam integer BASE = 'h1800 / 2;             // halfword address of the first; the page ends at 'h2000
   localparam integer FP = 'h2000 / 4096;            // the page that may fault (a halfword's page: >> 11)
   reg clk = 0, reset = 1;
   always #5 clk = !clk;

   reg              start = 0, kill = 0, c_v = 0, c_ack, x_ok, x_fault;
   reg  [VW-1:0]    start_a = 0;
   reg  [127:0]     c_data = 0;
   wire             c_req, fw_en, fault, fault_hi;
   wire [VW-4:0]    c_a;
   wire [VW-1:0]    br_a, x_a, fault_a;
   wire [UB+4+2*VW-1:0] fw_data;
   reg              br_taken, br_in, br_fo;
   ts_fill #(.VW(VW), .UW(UW), .NU(NU)) dut (
      .clk(clk), .reset(reset), .fs_off(1'b0), .vs_off(1'b0), .start(start), .start_a(start_a), .kill(kill),
      .x_a(x_a), .x_ok(x_ok), .x_fault(x_fault), .c_req(c_req), .c_a(c_a), .c_ack(c_ack), .c_v(c_v),
      .c_data(c_data), .br_a(br_a), .br_taken(br_taken), .br_in(br_in), .br_fo(br_fo),
      .fw_en(fw_en), .fw_data(fw_data), .fault(fault), .fault_hi(fault_hi), .fault_a(fault_a));

   // ---- the program ----
   reg [15:0]   mem [0:65535];                       // halfwords
   integer      at [0:NI-1], kind [0:NI-1], len [0:NI-1], tgi [0:NI-1];   // kind: 0 addi, 1 c.addi, 2 beq, 3 jal, 4 ret
   reg [31:0]   exp [0:NI-1];
   integer      idx_of [integer];                     // halfword address -> instruction
   function automatic [31:0] encb(input integer off);
      reg [12:0] o; o = 13'(off);
      encb = {o[12], o[10:5], 5'd0, 5'd0, 3'b000, o[4:1], o[11], 7'b1100011};
   endfunction
   function automatic [31:0] encj(input integer off);
      reg [20:0] o; o = 21'(off);
      encj = {o[20], o[10:1], o[11], o[19:12], 5'd0, 7'b1101111};
   endfunction
   function automatic integer dirf(input integer a);
      reg [31:0] z; z = 32'(a) * 32'h9E3779B1; dirf = int'(z[23]);
   endfunction
   function automatic integer inf(input integer a);   // a not-taken branch may sit inside the trace
      reg [31:0] z; z = 32'(a) * 32'h85EBCA6B; inf = int'(z[19] | z[27]);
   endfunction
   function automatic integer fof(input integer a);   // a taken branch may be followed
      reg [31:0] z; z = 32'(a) * 32'hC2B2AE35; fof = int'(z[21] | z[13]);
   endfunction
   always @* begin br_taken = dirf(int'(br_a)) != 0; br_in = inf(int'(br_a)) != 0; br_fo = fof(int'(br_a)) != 0; end
   integer i, a, r, off;
   initial begin
      for (i = 0; i < 65536; i = i + 1) mem[i] = 16'h0001;    // c.nop
      a = BASE;
      for (i = 0; i < NI; i = i + 1) begin
         r = int'($urandom % 100);
         kind[i] = r < 40 ? 0 : r < 70 ? 1 : r < 85 ? 2 : r < 95 ? 3 : 4;
         if (a == FP * 2048 - 2) kind[i] = 1;          // a c.addi, then an addi straddling into the
         if (a == FP * 2048 - 1) kind[i] = 0;          // faulting page
         len[i] = kind[i] == 1 ? 1 : 2;
         at[i] = a; idx_of[a] = i; a = a + len[i];
      end
      for (i = 0; i < NI; i = i + 1) begin
         // a target near by: an instruction start within 600 instructions (beq reaches 4 KiB), and
         // like a start, 50 short of the end, so a trace (8 at most) never runs off the program
         tgi[i] = i + int'($urandom % 600) - 300;
         if (tgi[i] < 0) tgi[i] = 0;
         if (tgi[i] > NI - 50) tgi[i] = NI - 50;
         off = 2 * (at[tgi[i]] - at[i]);
         case (kind[i])
            0, 1: exp[i] = 32'h00108093;              // addi x1, x1, 1 (c.addi x1, 1 expands to it)
            2: exp[i] = encb(off);
            3: exp[i] = encj(off);
            default: exp[i] = 32'h00008067;           // jalr x0, 0(x1)
         endcase
         if (kind[i] == 1) mem[at[i]] = 16'h0085;
         else begin mem[at[i]] = exp[i][15:0]; mem[at[i] + 1] = exp[i][31:16]; end
      end
   end

   // ---- translation: refused at random; the faulting page's walks complete at random cycles ----
   reg flt = 0;                                      // this start's second page faults
   always @(negedge clk) begin
      x_fault = flt && (int'(x_a) >> 11) == FP && ($urandom % 3 == 0);
      x_ok    = !(flt && (int'(x_a) >> 11) == FP) && ($urandom % 5 != 0);
      c_ack   = $urandom % 4 != 0;
   end

   // ---- chunks, in order, after a random delay; garbage after a kill ----
   integer wait_c = -1, j;
   reg          busy_c = 0, killed = 0;
   reg [VW-4:0] ca;
   always @(posedge clk) begin
      c_v <= 1'b0;
      if (kill) killed <= 1'b1;
      if (c_req && c_ack) begin
         if (busy_c) $fatal(1, "tb: a second chunk request in flight");
         busy_c <= 1'b1; ca <= c_a; killed <= 1'b0; wait_c <= int'($urandom % 6);
      end else if (busy_c) begin
         if (wait_c == 0) begin
            for (j = 0; j < 8; j = j + 1) c_data[j*16 +: 16] <= killed || kill ? 16'hdead : mem[16'({ca, 3'd0} + j)];
            c_v <= 1'b1; busy_c <= 1'b0;
         end else wait_c <= wait_c - 1;
      end
   end

   // ---- the oracle: the row from instruction s ----
   integer o_n, o_st, o_nx, o_cut, o_end;
   integer o_ix [0:NU-1], o_fo [0:NU-1];
   function automatic [2:0] kd_of(input integer kk);  // ts_fill's K_*
      kd_of = kk == 2 ? 3'd1 : kk == 3 ? 3'd2 : kk == 4 ? 3'd6 : 3'd0;
   endfunction
   function automatic integer pg_fault(input integer x);   // instruction x touches the faulting page
      pg_fault = flt && ((at[x] >> 11) == FP || (len[x] == 2 && ((at[x] + 1) >> 11) == FP)) ? 1 : 0;
   endfunction
   task automatic trace(input integer s);
      integer x, last, fall, tk, fo, hw;
      o_n = 0; x = s; last = 0; o_cut = 0; o_end = 0;
      while (last == 0) begin
         if (pg_fault(x) != 0) begin o_cut = 1; last = 1; end
         else begin
            o_ix[o_n] = x;
            fall = at[x] + len[x];
            hw = at[x] + len[x] - 1;
            tk = kind[x] == 3 || kind[x] == 4 || (kind[x] == 2 && dirf(hw) != 0) ? 1 : 0;
            // followed: a jal, or a taken branch the counters follow, to its own page, not the row's eighth
            fo = o_n != NU - 1 && (at[tgi[x]] >> 11) == (at[x] >> 11)
                 && (kind[x] == 3 || (kind[x] == 2 && dirf(hw) != 0 && fof(hw) != 0)) ? 1 : 0;
            o_fo[o_n] = fo;
            o_end = kind[x] == 4 ? 1 : 0;
            last = (tk != 0 && fo == 0) || (kind[x] == 2 && dirf(hw) == 0 && inf(hw) == 0) || o_n == NU - 1
                   || (fo == 0 && (fall >> 11) != (at[x] >> 11)) ? 1 : 0;
            o_st = (kind[x] == 2 || kind[x] == 3) ? at[tgi[x]] : fall;
            o_nx = tk != 0 && kind[x] != 4 ? at[tgi[x]] : fall;
            o_n = o_n + 1;
            x = fo != 0 ? tgi[x] : x + 1;
         end
      end
   endtask

   integer cyc = 0, rows = 0, cuts = 0, faults = 0, kills = 0, starts = 0, cur, quiet = 0, k, ins, nt;
   integer wt = -1, adopts = 0;                       // cycles to the next start; starts the fill ran ahead to
   integer healed = 0, heals = 0;                     // the fault op waits for a page that faults no more
   reg [UW-1:0] u;
   task automatic fail(input string s);
      $display("TS-FILL-TB FAIL at cycle %0d, row %0d from %h: %s", cyc, rows, at[cur], s); $finish;
   endtask
   // the next start: the next trace, or anywhere; after a kill the faulting page may change (in the
   // core a valid translation changes only with one: the fill keeps its chunks from row to row)
   task automatic restart(input integer t, input integer killed);
      cur = t >= 0 ? t : int'($urandom % (NI - 50));
      if (killed != 0) flt = $urandom % 4 == 0;
      start = 1; start_a = VW'(at[cur]); starts = starts + 1; healed = 0;
   endtask
   initial begin
      repeat (4) @(posedge clk);
      reset <= 0;
      @(negedge clk); restart(-1, 1);
      while (rows < 100000) begin
         @(negedge clk);
         cyc = cyc + 1; quiet = quiet + 1; kill = 0; start = 0;
         // the store looks the next row up and misses some cycles later: the fill runs ahead meanwhile,
         // and nothing of it shows until the start
         if (wt >= 0 && (fw_en || fault)) fail("a row or a fault op before its start");
         if (wt == 0) begin
            if (dut.spec && dut.ra == VW'(at[nt])) adopts = adopts + 1;
            restart(nt, 0); wt = -1;
         end else if (wt > 0) wt = wt - 1;
         if (fw_en) begin
            quiet = 0;
            trace(cur);
            if (o_n == 0) fail("a row where the fault op was due");
            if (int'(fw_data[UB+2:UB]) != o_n - 1) fail($sformatf("count %0d, expected %0d", fw_data[UB+2:UB] + 1, o_n));
            if (int'(fw_data[UB+4+VW +: VW]) != at[cur]) fail("the row's address");
            // (an indirect jump's successor is the predictor's: the row's is unused)
            if (o_end == 0 && int'(fw_data[UB+4 +: VW]) != o_st) fail($sformatf("taken successor %h, expected %h", fw_data[UB+4 +: VW], o_st));
            for (k = 0; k < o_n; k = k + 1) begin
               u = fw_data[k*UW +: UW]; ins = o_ix[k];
               if (kind[ins] == 1 ? u[15:0] != 16'h0085 : u[29:0] != exp[ins][31:2])
                  fail($sformatf("uop %0d: %h, expected %h", k, u[29:0], exp[ins]));
               if (u[30] != (kind[ins] == 1)) fail($sformatf("uop %0d: rvc", k));
               if (u[45:43] != kd_of(kind[ins])) fail($sformatf("uop %0d: kind %0d", k, u[45:43]));
               if (int'(u[41:31]) != (at[ins] & 'h7ff)) fail($sformatf("uop %0d: offset", k));
               if (u[42] != ((k == o_n - 1 && o_cut == 0) || o_fo[k] != 0)) fail($sformatf("uop %0d: the bundle's end", k));
            end
            rows = rows + 1; cuts = cuts + o_cut;
            nt = o_cut != 0 || o_end != 0 || !idx_of.exists(o_nx) || $urandom % 50 == 0 ? -1 : idx_of[o_nx];
            if (nt > NI - 50) nt = -1;
            wt = int'($urandom % 14);
         end else if (fault && healed == 0) begin
            trace(cur);
            if (o_n != 0) fail("a fault op where a row was due");
            if (int'(fault_a) != at[cur]) fail("the fault op's address");
            if (fault_hi != ((at[cur] >> 11) != FP)) fail("fault_hi");
            if (!fault_hi && int'(x_a) != at[cur]) fail("the iMMU not held at the fault");
            if ($urandom % 8 == 0) begin
               flt = 0; healed = 1; heals = heals + 1;   // the entry made valid under the fault op
            end
            if ($urandom % 4 == 0) begin                  // the trap, or any redirect in the same cycle
               quiet = 0; faults = faults + 1; kill = 1;
               @(negedge clk); cyc = cyc + 1; kill = 0;
               restart(-1, 1);
            end
         end else if (wt != 0 && $urandom % 200 == 0) begin
            kill = 1; kills = kills + 1; wt = -1;
            @(negedge clk); cyc = cyc + 1; kill = 0;
            restart(-1, 1);
         end
         if (quiet > 500) fail("no row for 500 cycles");
      end
      $display("TS-FILL-TB PASS: %0d rows (%0d cut at a fault) from %0d starts (%0d it ran ahead to) in %0d cycles; %0d fault ops, %0d withdrawn, %0d kills",
               rows, cuts, starts, adopts, cyc, faults, heals, kills);
      $finish;
   end
endmodule
