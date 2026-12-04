`include "smolrv64_tags.vh"
`include "smolrv64_areg.vh"
`timescale 1ns/1ps
`default_nettype none

// riscv-tests harness for smolrv64_core: a flat byte memory at 0x80000000 serves both the
// combinational fetch window and the LSU's data port, and a store to `tohost`
// (+tohost=<hex>) ends the run -- 1 = PASS, else FAIL with test# = tohost>>1.
//
//   +hex=<file>    byte image, one hex byte per line (od -An -v -tx1)
//   +tohost=<hex>  tohost address (default 0x80001000)
//   +cycles=<n>    timeout (default 200000)
//   +trace=1       per-retire disassembly-free trace (pc/insn/rd)
`ifndef SMOLRV64_HW
 `define SMOLRV64_HW 8
`endif
`include "smolrv64_width.vh"
module tb;
   // HW defaults to the SHIPPING window (8 = 16 bytes), so the Verilator/iverilog riscv-tests
   // exercise the width the board runs -- until 2026-09-13 this tb hardcoded HW=2 (a full 32-bit
   // window every cycle, no partial window, no two-wide aligner path), the biggest coverage hole
   // for a width-parameterizable front end. Override with VDEFS=-DSMOLRV64_HW=2 for the old point.
   localparam PCW = 40, HW = `SMOLRV64_HW;   // PCW: a PC's bits (smolrv64_pc.vh)
   localparam AVW = $clog2(HW+2);
   localparam [63:0] BASE = 64'h8000_0000;
   // 4 MiB. 2 MiB is NOT enough: rv64ssvnapot-p-napot stores to PA 0x80208010 and
   // reads it back physically. The OoO probe's TB gets away with 2 MiB only because
   // its store buffer forwards the value to the load -- the store itself falls off
   // the end of the array. This core has no store buffer, so the memory must be real.
   localparam        SIZE = 1<<22;

   reg  clk = 0; always #5 clk = ~clk;
   reg  clk2x = 1; always #2.5 clk2x = ~clk2x;   // its rising edges on clk's
   reg  reset;

   wire [PCW-1:0]   imem_addr;                 // the fetch PC's PA
   wire             ic_req;                    // the fetch ring's I$ port: a pair per request,
   wire [63:0]      ic_pa;                     // answered the next cycle, in order
   wire [`SMOLRV64_ICTAG_W-1:0] ic_tag;
   reg              ic_valid;
   reg  [63:0]      ic_pa_q;
   reg  [`SMOLRV64_ICTAG_W-1:0] ic_rtag;
   reg  [127:0]     ic_data;
   wire [63:0]      dmem_raddr, dmem_waddr, dmem_wdata;
   reg  [63:0]      dmem_rdata;
   wire             dmem_ren, dmem_wen;
   wire             dmem_rfast;  wire [`SMOLRV64_LQB-1:0] dmem_rtag;
   wire [7:0]       dmem_wmask;
   localparam integer PABITS = `SMOLRV64_PABITS;
   wire [PABITS-1:0] ptw_addr, dptw_addr;
   wire             ptw_read, dptw_read;
   reg  [63:0]      ptw_rdata, dptw_rdata;
   reg              ptw_rvalid, dptw_rvalid;
   localparam       IW = `SMOLRV64_IW;
   wire [IW-1:0]    retire;
   wire [IW*PCW-1:0] retire_pc;
   wire [IW*32-1:0] retire_insn;
   wire             redirect;
   wire [PCW-1:0]   redirect_target;

   wire [15:0]      lsu_err;   // the LSU's integrity-log bits: never nonzero in a passing run
   always @(posedge clk) if (|lsu_err)
      $fatal(1, "tb: smolrv64_lsu err=%h rose without its $fatal -- an integrity-log condition is wired wrong", lsu_err);
   wire [15:0]      fe_err;    // the frontend's integrity-log bits, likewise
   always @(posedge clk) if (|fe_err)
      $fatal(1, "tb: smolrv64_frontend fe_err=%h rose without its $fatal -- an integrity-log condition is wired wrong", fe_err);
   smolrv64_core #(.PCW(PCW), .HW(HW), .RESET_PC(BASE)) dut
     (.clk(clk), .clk2x(clk2x), .reset(reset),
      .imem_addr(imem_addr), .imem_ctx_chg(), .ic_busy(1'b0),
      .ic_req(ic_req), .ic_va(), .ic_pa(ic_pa), .ic_tag(ic_tag),
      .ic_ack(1'b1), .ic_valid(ic_valid), .ic_data(ic_data), .ic_rtag(ic_rtag),
      .hw_ip(12'd0), .mtime(64'd0),           // device-less: no CLINT/PLIC
      .hpm_dc_access(1'b0), .hpm_dc_miss(1'b0), .hpm_ic_access(1'b0), .hpm_ic_miss(1'b0),
      .dmem_raddr(dmem_raddr), .dmem_ren(dmem_ren), .dmem_runcached(),
      .dmem_rdata(dmem_rdata), .dmem_rvalid(1'b1),
      // the tagged fast path against this always-valid memory: a fast read is answered the cycle
      // after it is presented, from a register, with the tag it carries -- which is the tag that
      // cycle's answer can carry, named a cycle ahead as a cache names it
      .dmem_rfast(dmem_rfast), .dmem_rtag(dmem_rtag), .dmem_rvalid_c(fv_q),
      .dmem_rtag_resp(ftag_q), .dmem_rdata_c(fdata_q), .dmem_rbusy(1'b0),
      .dmem_pre_a(dmem_rtag), .dmem_pre_b({`SMOLRV64_LQB{1'b0}}), .dmem_src_b(1'b0),
      // M's own start needs a memory that answers two cycles on and drops a cancelled read; this
      // one answers in the request's cycle, so every load goes the queue's way here
      .dmem_fv(), .dmem_fpa(), .dmem_ftag(), .dmem_fhint(), .dmem_fcancel(), .dmem_fok(1'b0), .dmem_fans(1'b0),
      .dmem_wen(dmem_wen), .dmem_waddr(dmem_waddr), .dmem_wdata(dmem_wdata),
      .dmem_wmask(dmem_wmask), .dmem_wuncached(),
      .dmem_cbo(), .dmem_cbo_zero(), .dmem_cbo_keep(), .dmem_wready(1'b1), .dmem_waccept(1'b1), .dmem_wroom(1'b1),
      .dmem_idle(), .ifence(),
      .ptw_addr(ptw_addr), .ptw_read(ptw_read),
      .ptw_rdata(ptw_rdata), .ptw_rvalid(ptw_rvalid),
      .dptw_addr(dptw_addr), .dptw_read(dptw_read),
      .dptw_rdata(dptw_rdata), .dptw_rvalid(dptw_rvalid),
            .retire(retire), .retire_pc(retire_pc), .retire_insn(retire_insn),
      .redirect(redirect), .redirect_target(redirect_target), .lsu_err(lsu_err), .fe_err(fe_err));

   // ---------------------------------------------------------- byte memory
   reg [7:0] mem [0:SIZE-1];
   function [63:0] rd64(input [63:0] addr);
      reg [63:0] a; integer b;
      begin a = addr - BASE;
         rd64 = 64'd0;
         for (b=0;b<8;b=b+1) rd64[b*8 +: 8] = mem[a+b];
      end
   endfunction

   // Explicit sensitivity, NOT @* -- @* over a 2M-entry array makes iverilog's
   // elaborator enumerate every word and hang. `wtick` re-evaluates after a store.
   reg wtick = 0;
   integer m;
   always @(posedge clk) begin
      ic_valid <= ~reset & ic_req;
      if (ic_req) begin ic_pa_q <= ic_pa; ic_rtag <= ic_tag; end
   end
   always @(ic_pa_q or wtick)
      for (m=0;m<16;m=m+1) ic_data[m*8 +: 8] = mem[(ic_pa_q-BASE)+m];
   always @(dmem_raddr or wtick) dmem_rdata = rd64(dmem_raddr);
   reg                       fv_q;
   reg [`SMOLRV64_LQB-1:0]   ftag_q;
   reg [63:0]                fdata_q;
   initial fv_q = 1'b0;
   always @(posedge clk) begin
      fv_q <= ~reset & dmem_ren & dmem_rfast;  ftag_q <= dmem_rtag;  fdata_q <= dmem_rdata;
   end

   // page-table walkers (instruction side + data side): registered PTE reads
   always @(posedge clk) begin
      ptw_rvalid <= ptw_read;
      if (ptw_read) ptw_rdata <= rd64({{(64-PABITS){1'b0}}, ptw_addr});
      dptw_rvalid <= dptw_read;
      if (dptw_read) dptw_rdata <= rd64({{(64-PABITS){1'b0}}, dptw_addr});
   end

   // -------------------------------------------------------- exit monitor
   reg [63:0] tohost;
   integer    c, b2, rk, ncyc, trace = 0, nret = 0;
   reg        done;
   reg [8*256-1:0] hexfile;
   initial begin
      tohost = 64'h8000_1000;
      ncyc   = 200000;
      ptw_rvalid = 1'b0; dptw_rvalid = 1'b0; done = 1'b0;
      if (!$value$plusargs("hex=%s", hexfile)) begin
         $display("FATAL: need +hex=<file>"); $finish;
      end
      // zero first: an unmapped PTE then reads V=0 (clean page fault) instead of X
      for (m=0; m<SIZE; m=m+1) mem[m] = 8'd0;
      $readmemh(hexfile, mem);
      if ($value$plusargs("tohost=%h", tohost)) ;
      if ($value$plusargs("cycles=%d", ncyc)) ;

      reset = 1; @(negedge clk); @(negedge clk); reset = 0;

      if ($value$plusargs("trace=%d", trace)) ;
      if ($test$plusargs("vcd")) begin $dumpfile("/tmp/core.vcd"); $dumpvars(0, dut); end

      // `done` ends the loop explicitly rather than relying on $finish to abort it:
      // iverilog stops on the spot, but Verilator finishes the current time slot, so
      // a bare $finish here let the loop run on and print a bogus TIMEOUT after PASS.
      for (c=0; c<ncyc && !done; c=c+1) begin
         @(negedge clk);
         for (rk = 0; rk < IW; rk = rk + 1) if (retire[rk]) begin
            nret = nret + 1;
            if (trace &&  dut.rf_we[rk]) $display("[%0d] R pc=%h insn=%h x%0d=%h", c, retire_pc[rk*PCW +: PCW],
                                                 retire_insn[rk*32 +: 32], dut.rf_wa[rk*`AREG_W +: `AREG_W], dut.rf_wd[rk*64 +: 64]);
            if (trace && !dut.rf_we[rk]) $display("[%0d] R pc=%h insn=%h", c, retire_pc[rk*PCW +: PCW], retire_insn[rk*32 +: 32]);
         end
         if (trace) begin
            if (dmem_wen) $display("[%0d]   ST @%h data=%h mask=%b", c, dmem_waddr, dmem_wdata,
                                   dmem_wmask);
            if (redirect) $display("[%0d] REDIRECT -> %h", c, redirect_target);
         end
         if (dmem_wen && (dmem_waddr - (dmem_waddr%8)) == tohost && dmem_wmask[0]) begin
            if (dmem_wdata[31:0] == 32'd1) $display("RISCV-TEST PASS retires=%0d", nret);
            else $display("RISCV-TEST FAIL test=%0d (tohost=%h) retires=%0d",
                          dmem_wdata[31:1], dmem_wdata, nret);
            done = 1'b1;
         end
      end
      if (!done)
         $display("RISCV-TEST TIMEOUT after %0d cycles (pc~%h) retires=%0d", ncyc, imem_addr, nret);
      $display("LANEBUF peak occupancy per lane: %0d %0d %0d (of %0d), cycles at >=3: %0d",
               lbpk[0], lbpk[1], lbpk[2], dut.LBN, lb3);
      // Without this the clock keeps toggling after the verdict is printed, stdout is never
      // flushed, and the process never exits: every test "hangs" at 100% CPU with NO output.
      // cb02868 lost it to a line-range `sed -i '134,149d'` that was one line too long while
      // removing debug $displays -- a deleted line leaves no trace, so re-reading the region
      // looked fine. Diff a line-range edit; do not eyeball it.
      $finish;
   end

   // the lanes' landing buffers: the peak occupancy and the cycles near full (the overflow
   // assertion is the core's; this says how close a run came). +lbtrace=<n> prints lane A's
   // pushes and drains for the first n cycles (from +lbfrom=<cycle>) a stream lands or its buffer holds an entry.
   integer lbpk [0:2], lb3, lbk, lbtrace = 0, lbcyc = 0, lbfrom = 0;
   initial begin lbpk[0] = 0; lbpk[1] = 0; lbpk[2] = 0; lb3 = 0; if ($value$plusargs("lbtrace=%d", lbtrace)) ; if ($value$plusargs("lbfrom=%d", lbfrom)) ; end
   always @(posedge clk) if (!reset) begin
      lbcyc = lbcyc + 1;
      for (lbk = 0; lbk < 3; lbk = lbk + 1)
         if (dut.lb_n[lbk] > lbpk[lbk]) lbpk[lbk] = dut.lb_n[lbk];
      if (dut.lb_n[0] >= 3 || dut.lb_n[1] >= 3 || dut.lb_n[2] >= 3) lb3 = lb3 + 1;
      if (lbtrace > 0 && (dut.lb_n[0] >= 1 || dut.p2[0] || dut.p0[0] || dut.pl[0]) && lbcyc >= lbfrom) begin
         lbtrace = lbtrace - 1;
         $display("[%0d] LB0 n=%0d en0=%b en2=%b by0=%b by2=%b p0=%b p2=%b drain=%b free=%b | ld_land=%b lq=%0d f_v=%b icr_v=%b fpres=%b fpbusy=%b | head=%0d d_take=%b",
                  lbcyc, dut.lb_n[0], dut.en0[0], dut.en2[0], dut.by0[0], dut.by2[0], dut.p0[0], dut.p2[0], dut.lb_drain[0], dut.lb_free[0],
                  dut.ld_land, dut.lq_occ, dut.f_valid, dut.icr_v, dut.fp_res_valid, dut.fpu_busy, dut.rob_head_idx, dut.d_take);
      end
   end

   // +ftrace=<n>: the F stage a cycle, for n cycles from +ffrom=<cycle>: its uop and what it did --
   // D an FPU dispatch, T taken into icr, M taken by smolrv64_vmd, else held (r: smolrv64_vmd's
   // result has icr, i: icr is not free, u: a multi-cycle unit runs, m: smolrv64_vmd is not ready,
   // f: the FPU does not take it), "-" empty; L a landing (its shard); then the F2 lane's stage (its uop,
   // "-" empty) and K its landing from icr2
   integer ftrace = 0, ffrom = 0, fcyc = 0;
   initial begin if ($value$plusargs("ftrace=%d", ftrace)) ;  if ($value$plusargs("ffrom=%d", ffrom)) ; end
   always @(posedge clk) if (!reset) begin
      fcyc = fcyc + 1;
      if (ftrace > 0 && fcyc >= ffrom) begin
         ftrace = ftrace - 1;
         $display("[%0d] F %s %h %h %s%s | F2 %s %s", fcyc, !dut.f_valid ? "-" : dut.fp_disp ? "D" : dut.icr_take ? "T" : dut.md_go ? "M"
                  : dut.f_md ? "m" : dut.vmd_rv ? "r" : !dut.icr_free ? "i" : (dut.f_mc && !dut.mc_done) ? "u" : "f",
                  dut.f_insn, dut.f_vpos, dut.fp_land ? "L" : " ", dut.fp_land ? (dut.ft_sh == 3'd6 ? "v" : dut.ft_sh == 3'd7 ? "l" : dut.ft_sh[2] ? "f" : "x") : " ",
                  dut.f2_v ? $sformatf("%h", dut.f2_insn) : "-       ", dut.icr2_v ? "K" : " ");
      end
   end

   // +dstall: the dispatch stalls by cause (smolrv64_core's st_* buckets), printed at the end; the
   // scheduler bucket split into the F side's credit (cr_f) and the rest
   integer dstall = 0, ds_rob = 0, ds_f = 0, ds_q = 0, ds_rn = 0, ds_sq = 0, ds_lq = 0, dsk;
   integer ds_sh [0:7];                         // ...the rename bucket by shard low
   initial for (dsk = 0; dsk < 8; dsk = dsk + 1) ds_sh[dsk] = 0;
   initial if ($test$plusargs("dstall")) dstall = 1;
   always @(posedge clk) if (!reset && dstall != 0) begin
      if (dut.st_rob) ds_rob = ds_rob + 1;
      if (dut.st_iq & dut.fe_hd_gc[dut.GC_FC] & ~dut.cr_f[0]) ds_f = ds_f + 1;
      else if (dut.st_iq) ds_q = ds_q + 1;
      if (dut.st_rn) begin ds_rn = ds_rn + 1;  for (dsk = 0; dsk < 8; dsk = dsk + 1) if (dut.rn_shard_low[dsk]) ds_sh[dsk] = ds_sh[dsk] + 1; end
      if (dut.st_sq) ds_sq = ds_sq + 1;
      if (dut.st_lq) ds_lq = ds_lq + 1;
   end
   final if (dstall != 0)
      $display("DSTALL rob %0d f-credit %0d other-iq %0d rename %0d (shards low %0d %0d %0d %0d %0d %0d %0d %0d) sq %0d lq %0d",
               ds_rob, ds_f, ds_q, ds_rn, ds_sh[0], ds_sh[1], ds_sh[2], ds_sh[3], ds_sh[4], ds_sh[5], ds_sh[6], ds_sh[7], ds_sq, ds_lq);

   // apply stores after the monitor has seen them
   always @(posedge clk) if (!reset && dmem_wen) begin
      for (b2=0;b2<8;b2=b2+1)
         if (dmem_wmask[b2]) mem[(dmem_waddr-BASE)+b2] <= dmem_wdata[b2*8 +: 8];
      wtick <= ~wtick;
   end
endmodule

`default_nettype wire
