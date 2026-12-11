// tb_ts_fill: the trace store's fill side (ts_fill.v) against an oracle over a random program.
//
// The program mixes addi, c.addi, beq, jal and jalr across a page boundary, so instructions straddle
// lines and traces end at the page. Branches and jumps target instruction starts; the predictor's
// direction is a hash of the branch's address. Lines come back after a random delay. From a random
// start the fill builds traces back to back; every row is checked against the oracle's trace: the
// count, each uop's expanded instruction, RVC bit, page offset and last bit, stop and both
// successors, and the successor the fill goes on to.
`timescale 1ns/1ps
module tb;
   localparam integer VW = 38, UW = 62, NU = 8, UB = NU * UW;
   localparam integer NI = 1400;                     // instructions
   localparam integer BASE = 'h1800 / 2;             // halfword address of the first; the page ends at 'h2000
   reg clk = 0, reset = 1;
   always #5 clk = !clk;

   reg              start = 0, kill = 0, l_v = 0;
   reg  [VW-1:0]    start_a = 0;
   reg  [511:0]     l_data = 0;
   wire             l_req, fw_en, nx_stop;
   wire [VW-6:0]    l_a;
   wire [VW-1:0]    br_a, nx_a;
   wire [575:0]     fw_data;
   reg              br_taken;
   ts_fill #(.VW(VW), .UW(UW), .NU(NU)) dut (
      .clk(clk), .reset(reset), .fs_off(1'b0), .vs_off(1'b0), .start(start), .start_a(start_a), .kill(kill),
      .l_req(l_req), .l_a(l_a), .l_v(l_v), .l_data(l_data), .br_a(br_a), .br_taken(br_taken),
      .fw_en(fw_en), .fw_data(fw_data), .nx_a(nx_a), .nx_stop(nx_stop));

   // ---- the program ----
   reg [15:0]   mem [0:65535];                       // halfwords
   integer      at [0:NI-1], kind [0:NI-1], len [0:NI-1], tgi [0:NI-1];   // kind: 0 addi, 1 c.addi, 2 beq, 3 jal, 4 jalr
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
   always @* br_taken = dirf(int'(br_a)) != 0;
   integer i, a, r, off;
   initial begin
      for (i = 0; i < 65536; i = i + 1) mem[i] = 16'h0001;    // c.nop
      a = BASE;
      for (i = 0; i < NI; i = i + 1) begin
         r = int'($urandom % 100);
         kind[i] = r < 40 ? 0 : r < 70 ? 1 : r < 85 ? 2 : r < 95 ? 3 : 4;
         len[i] = kind[i] == 1 ? 1 : 2;
         at[i] = a; idx_of[a] = i; a = a + len[i];
      end
      for (i = 0; i < NI; i = i + 1) begin
         // a target near by: an instruction start within 600 instructions (beq reaches 4 KiB)
         tgi[i] = i + int'($urandom % 600) - 300;
         if (tgi[i] < 0) tgi[i] = 0;
         if (tgi[i] >= NI) tgi[i] = NI - 1;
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

   // ---- lines, after a random delay ----
   integer wait_l = -1, j;
   always @(posedge clk) begin
      l_v <= 1'b0;
      if (l_req && !l_v) begin
         if (wait_l < 0) wait_l <= int'($urandom % 6);
         else if (wait_l == 0) begin
            for (j = 0; j < 32; j = j + 1) l_data[j*16 +: 16] <= mem[{l_a, 5'd0} + j];
            l_v <= 1'b1; wait_l <= -1;
         end else wait_l <= wait_l - 1;
      end
   end

   // ---- the oracle: the trace from instruction s ----
   integer o_n, o_stop, o_st, o_sn, o_nx;
   integer o_ix [0:NU-1];
   task automatic trace(input integer s);
      integer x, last, fall, pg;
      o_n = 0; x = s; last = 0;
      while (!last) begin
         o_ix[o_n] = x;
         fall = at[x] + len[x];
         pg = (fall >> 11) != (at[x] >> 11);
         o_stop = kind[x] == 4;
         last = o_stop || kind[x] == 3 || (kind[x] == 2 && dirf(at[x]) != 0) || o_n == NU - 1 || pg;
         o_st = (kind[x] == 2 || kind[x] == 3) ? at[tgi[x]] : fall;
         o_sn = kind[x] == 3 ? at[tgi[x]] : fall;
         o_nx = (kind[x] == 3 || (kind[x] == 2 && dirf(at[x]) != 0)) ? at[tgi[x]] : fall;
         o_n = o_n + 1;
         x = x + 1;
      end
   endtask

   integer cyc = 0, rows = 0, starts = 0, cur, quiet = 0, k, ins;
   reg [UW-1:0] u;
   task automatic fail(input string s);
      $display("TS-FILL-TB FAIL at cycle %0d, row %0d from %h: %s", cyc, rows, at[cur], s); $finish;
   endtask
   initial begin
      repeat (4) @(posedge clk);
      reset <= 0;
      cur = int'($urandom % (NI - 50));
      @(negedge clk); start = 1; start_a = VW'(at[cur]); starts = starts + 1;
      @(negedge clk); start = 0;
      while (rows < 100000) begin
         @(negedge clk);
         cyc = cyc + 1; quiet = quiet + 1; kill = 0; start = 0;
         if (fw_en) begin
            quiet = 0;
            trace(cur);
            if (int'(fw_data[UB+2:UB]) != o_n - 1) fail($sformatf("count %0d, expected %0d", fw_data[UB+2:UB] + 1, o_n));
            if (fw_data[UB+3] != (o_stop != 0)) fail("stop");
            if (!o_stop && int'(fw_data[UB+4 +: VW]) != o_st) fail("taken successor");
            if (!o_stop && int'(fw_data[UB+4+VW +: VW]) != o_sn) fail("not-taken successor");
            if (!o_stop && int'(nx_a) != o_nx) fail("the next trace");
            for (k = 0; k < o_n; k = k + 1) begin
               u = fw_data[k*UW +: UW]; ins = o_ix[k];
               if (u[29:0] != exp[ins][31:2]) fail($sformatf("uop %0d: %h, expected %h", k, {u[29:0], 2'b11}, exp[ins]));
               if (u[30] != (kind[ins] == 1)) fail($sformatf("uop %0d: rvc", k));
               if (int'(u[41:31]) != (at[ins] & 'h7ff)) fail($sformatf("uop %0d: offset", k));
               if (u[42] != (k == o_n - 1)) fail($sformatf("uop %0d: last", k));
            end
            rows = rows + 1;
            // go on with the next trace, unless it stops or leaves the program; now and then restart
            if (o_stop || !idx_of.exists(o_nx) || idx_of[o_nx] > NI - 50 || $urandom % 50 == 0) begin
               kill = 1;
               @(negedge clk); cyc = cyc + 1; kill = 0;
               cur = int'($urandom % (NI - 50));
               start = 1; start_a = VW'(at[cur]); starts = starts + 1;
            end else cur = idx_of[o_nx];
         end
         if (quiet > 500) fail("no row for 500 cycles");
      end
      $display("TS-FILL-TB PASS: %0d rows from %0d starts in %0d cycles", rows, starts, cyc);
      $finish;
   end
endmodule
