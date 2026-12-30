`default_nettype none
// ts_fill: the trace store's fill side (docs/PLAN-2026-12-08-trace-cache.md, "Integration").
//
// From the store's missing address it builds one row: one instruction a cycle (a followed
// transfer's target a cycle later) out of a two-chunk buffer (16 bytes each: the chunk holding pc
// and the next, so a 32-bit instruction may straddle them), decoded by one decode slot, its uop
// written into the row's next slot. A trace ends at its eighth instruction, a jump or a conditional
// branch the bimodal counters neither let inside (not taken) nor follow (taken, to a target in the
// page), a page's end, or a serialising, CSR, fence.i or illegal instruction. The row goes to
// ts_store (fw_en), which restarts at it and delivers it.
//
// THE CHUNKS come through the iMMU and the I$, one request at a time: x_a is the halfword whose
// translation the request needs (pc, or the straddle's high halfword in the next page), x_v says
// the fill needs it (the iMMU walks for nothing else), and a request goes out once it translates. The chunks stay across rows; a kill (a redirect or a freeze)
// drops them, and the answer to a request in flight then. A translation fault at the row's first
// instruction is the fault op (fault, fault_hi), held until a kill; at a later instruction the row
// ends before it, and the store's next miss finds the fault there.
//
// RUNNING AHEAD: a row that ends in neither an indirect jump nor a break names the row after it (its
// taken successor or its fall-through), and the fill goes on to build that one while the store
// delivers and looks it up. The row waits, complete or not, and its fault op stays hidden, until a
// start: at its address it is the store's (written at once if complete), anywhere else it is dropped.
//
// A uop (46 bits): the kind (3: K_* below), an end (1: the trace's last, or a followed taken
// transfer, whose target is the next uop), the halfword offset in the page (11), RVC (1), and the
// raw instruction (30: bits [31:2], or the 16 bits of an RVC one).
`include "smolrv64_irec.vh"
module ts_fill #(
   parameter integer VW   = 38,   // VA[38:1]
   parameter integer UW   = 46,
   parameter integer NU   = 8,
   parameter integer PCW  = 40,
   parameter integer SEQW = 8,
   parameter integer PDW  = 32,
   parameter integer FJ   = 1      // a jump that is not a call is followed to a target in its page
) (
   input  wire               clk,
   input  wire               reset,
   input  wire               fs_off,
   input  wire               vs_off,
   input  wire               start,         // build the row at start_a (the store's miss)
   input  wire [VW-1:0]      start_a,
   input  wire               kill,          // a redirect or a freeze
   // translation (the iMMU, this cycle) and the I$ (one request at a time, answered in order)
   output wire [VW-1:0]      x_a,
   output wire               x_v,           // ...needed: a chunk, or a fault's report
   input  wire               x_ok,
   input  wire               x_fault,
   output wire               c_req,
   output wire [VW-4:0]      c_a,           // the chunk: VA[38:4]
   input  wire               c_ack,
   input  wire               c_v,
   input  wire [127:0]       c_data,
   // the bimodal counters, for the conditional branch at br_a
   output wire [VW-1:0]      br_a,
   input  wire               br_taken,
   input  wire               br_in,         // ...and that it may sit inside the trace (not taken)
   input  wire               br_fo,         // ...or be followed to its target (taken)
   // the row
   output reg                fw_en,
   output wire [NU*UW+4+2*VW-1:0] fw_data,
   // the fault op
   output wire               fault,
   output reg                fault_hi,
   output wire [VW-1:0]      fault_a        // its instruction
);
   localparam integer UB = NU * UW;
   localparam integer NLI = NU - 1;
   localparam [2:0]   NL = NLI[2:0];
   localparam [2:0]   K_NONE = 3'd0, K_BR = 3'd1, K_JAL = 3'd2, K_CALLD = 3'd3, K_JALR = 3'd4,
                      K_CALLI = 3'd5, K_RET = 3'd6;
   reg           busy;
   reg  [VW-1:0] ra;                                      // the row's start
   reg  [VW-1:0] pc;                                      // the instruction being built
   reg  [127:0]  cb [0:1];                                // the chunks at pc's and the next
   reg  [VW-4:0] ct0, ct1;                                // their addresses (VA[38:4])
   reg  [1:0]    cv;
   reg  [2:0]    n;                                       // instructions in the row so far
   reg  [UB-1:0] row;
   reg           flt;                                     // the row's first instruction faults
   reg           spec;                                    // running ahead: no start has named the row
   reg           jp;                                      // pc goes to jt: a followed transfer's target
   reg  [VW-1:0] jt;
   reg           rdy;                                     // ...and it is complete

   // ---- the instruction at pc: halfwords h and h + 1 of the two chunks ----
   // A chunk goes to the slot its parity names, so the two slots are 16 consecutive halfwords
   // (mod 16) and pc[3:0] indexes them directly.
   wire          sel = pc[3];
   wire [255:0]  hw  = {cb[1], cb[0]};
   wire [3:0]    hn  = pc[3:0] + 4'd1;
   wire [15:0]   lo  = hw[{pc[3:0], 4'd0} +: 16];
   wire [15:0]   hi  = hw[{hn, 4'd0} +: 16];
   wire          rvc = lo[1:0] != 2'b11;
   wire [VW-4:0] want0 = pc[VW-1:3], want1 = pc[VW-1:3] + 1'b1;
   // slot s holds a chunk whose address has bit 0 = s: both slots are compared, and pc[3] picks
   wire          has0  = sel ? cv[1] && ct1 == want0 : cv[0] && ct0 == want0;
   wire          has1  = sel ? cv[0] && ct0 == want1 : cv[1] && ct1 == want1;
   wire          strad = !rvc && pc[2:0] == 3'd7;          // its high halfword is in the next chunk
   wire          have  = has0 && (!strad || has1);
   wire [31:0]   inst  = {hi, lo};

   // ---- decode ----
   wire [`IR_RECW-1:0] rec;
   smolrv64_dslot #(.PCW(PCW), .SEQW(SEQW), .PDW(PDW)) u_dec
     (.pdet({PDW{1'b0}}), .pc({{(PCW-VW-1){pc[VW-1]}}, pc, 1'b0}), .inst(inst), .seq_in({SEQW{1'b0}}), .pk(2'd0),
      .tgt({PCW{1'b0}}), .fault_op(1'b0), .cause(4'd0), .fault_hi(1'b0), .fs_off(fs_off), .vs_off(vs_off),
      .ux({`SMOLRV64_UX_W{1'b0}}), .ul(1'b1), .vst({`SMOLRV64_VST_W{1'b0}}),
      .q_rvc(1'b0), .q_pnpc({PCW{1'b0}}), .q_illegal(1'b0), .q_mis_taken(1'b0), .q_mis_nt(1'b0), .q_gc(16'd0),
      .qrec(), .rec(rec), .imm_wide());
   `IR_DECL(d_)
   assign `IR_REC(d_) = rec;

   // ---- the trace's end and the taken successor ----
   wire [VW-1:0] fall = pc + (rvc ? {{(VW-1){1'b0}}, 1'b1} : {{(VW-2){1'b0}}, 2'd2});
   wire [VW-1:0] tgt  = pc + {{(VW-31){d_imm32[31]}}, d_imm32[31:1]};   // the taken successor (s_t)
   // pc's loop holds no decode: pc steps to the fall-through, and a followed transfer's target waits a
   // cycle in jt, a cycle the fill takes no instruction. The target is in pc's page exactly when the
   // offset's halfwords above the page (imm[31:12]) cancel the carry out of the page offset's sum,
   // and a fall-through leaves the page only from its last halfword (or a 32-bit one from its last two)
   wire [11:0]   tlo  = {1'b0, pc[10:0]} + {1'b0, d_imm32[11:1]};
   wire          tin  = tlo[11] ? &d_imm32[31:12] : ~|d_imm32[31:12];
   wire          fx   = &pc[10:1] && (pc[0] || !rvc);
   wire          lrd  = d_rd[4:0] == 5'd1 || d_rd[4:0] == 5'd5;
   wire          lrs  = d_rs1[4:0] == 5'd1 || d_rs1[4:0] == 5'd5;
   wire [2:0]    kind = d_is_branch ? K_BR
                      : d_is_jalr  ? (lrd ? K_CALLI : lrs ? K_RET : K_JALR)
                      : d_is_jump  ? (lrd ? K_CALLD : K_JAL) : K_NONE;
   wire          brk  = d_is_serialize || d_is_fencei || d_is_csr || d_illegal;
   wire          tk   = d_is_jump || d_is_jalr || (d_is_branch && br_taken);
   // a taken transfer the trace goes on through: a jump (not a call) or a branch taken at STRONGEST, to
   // its own page (a uop holds a page offset); the bundle ends at it
   wire          fol  = !brk && n != NL && tin
                     && ((FJ != 0 && d_is_jump && !d_is_jalr && !lrd) || (d_is_branch && br_taken && br_fo));
   wire          last = brk || (tk && !fol) || (d_is_branch && !br_taken && !br_in) || n == NL
                     || (!fol && fx);
   assign br_a = pc + {{(VW-1){1'b0}}, !rvc};             // keyed by its last halfword, as the core trains
   wire [29:0]   raw  = rvc ? {14'd0, inst[15:0]} : inst[31:2];
   wire [UW-1:0] uop  = {kind, last || fol, pc[10:0], rvc, raw};   // the trace leaves the sequence

   // ---- translation and the chunk requests ----
   reg           out, drp;                                // a request in flight; its answer is stale
   reg           rq_s;                                    // the slot it fills
   reg  [VW-4:0] rq_a;
   wire          need0 = busy && !flt && !has0;
   wire          need1 = busy && !flt && has0 && !has1 && (strad || want1[VW-4:8] == pc[VW-1:11]);
   // a fault holds its halfword at the iMMU, whose walk then reports it again for the fault op
   assign x_a   = need0 || (flt && !fault_hi) ? pc : {want1, 3'd0};
   assign x_v   = need0 || need1 || flt;
   wire          ask   = (need0 || need1) && !out && !kill && !start && !jp;
   assign c_req = ask && x_ok;
   assign c_a   = need0 ? want0 : want1;
   // a fault: on pc's own chunk, or a straddle's high halfword; a prefetch in pc's page faults with it
   wire          xf    = ask && x_fault && (need0 || strad);

   // ---- building: a uop is registered with its slot (w_v, w_n, w_u) and written into the row a
   // cycle later, so decode ends at one register and not at the row's enables; the row goes out the
   // cycle after its last uop (or, at a fault past the first instruction, without it), with that
   // uop merged from the register, a cycle the fill takes no instruction ----
   wire          step = busy && have && !flt && !kill && !start && !fw_en && !jp;
   wire          cut  = xf && n != 3'd0 && !fw_en;         // a fault after the first: the row ends before it
   reg  [VW-1:0] s_t;                                     // the last instruction's taken successor
   reg  [2:0]    s_n1;
   reg           s_tk, s_ch;                              // it leaves the sequence; the row after is known
   reg           w_v;
   reg  [2:0]    w_n;
   reg  [UW-1:0] w_u;
   reg  [UB-1:0] row_m;                                   // the row with the registered uop in its slot
   integer       m;
   always @* begin
      row_m = row;
      for (m = 0; m < NU; m = m + 1) if (w_v && w_n == m[2:0]) row_m[m*UW +: UW] = w_u;
   end
   assign fw_data = {ra, s_t, 1'b0, s_n1, row_m};
   assign fault   = flt && !spec;
   assign fault_a = pc;
   wire          adopt = start && spec && start_a == ra;
   wire          fin   = (step && last) || cut;          // the row is complete
   wire          chain = fw_en && s_ch && !kill && !start;

   integer k;
   always @(posedge clk) begin
      w_v <= step;  w_n <= n;  w_u <= uop;
      for (k = 0; k < NU; k = k + 1) if (w_v && w_n == k[2:0]) row[k*UW +: UW] <= w_u;
      fw_en <= !reset && !kill && ((fin && !spec) || (adopt && rdy));
      if (reset || kill) begin busy <= 1'b0; flt <= 1'b0; spec <= 1'b0; rdy <= 1'b0; jp <= 1'b0; end
      else if (adopt) begin spec <= 1'b0; rdy <= 1'b0; end
      else if (start || chain) begin
         busy <= 1'b1; flt <= 1'b0; spec <= chain; rdy <= 1'b0; n <= 3'd0; jp <= 1'b0;
         ra   <= start ? start_a : s_tk ? s_t : pc;
         pc   <= start ? start_a : s_tk ? s_t : pc;
      end else if (jp) begin
         pc <= jt;  jp <= 1'b0;
      end else if (step) begin
         s_t  <= d_is_jump || d_is_branch ? tgt : fall;
         s_tk <= tk;
         s_ch <= !d_is_jalr && !brk;
         s_n1 <= n;
         if (last) begin busy <= 1'b0; rdy <= spec; end
         n  <= n + 1'b1;
         pc <= fall;  jp <= fol;  jt <= {pc[VW-1:11], tlo[10:0]};
      end else if (cut) begin busy <= 1'b0; rdy <= spec; s_ch <= 1'b0; end
      else if (xf && n == 3'd0 && !fw_en) begin flt <= 1'b1; fault_hi <= !need0; end
      else if (flt && x_ok) flt <= 1'b0;                 // a store has made the entry valid since: fetch after all
      if (!reset && start && busy && !spec) $fatal(1, "ts_fill: a start while a row is being built");
      if (!reset && step && (tin != (tgt[VW-1:11] == pc[VW-1:11]) || fx != (fall[VW-1:11] != pc[VW-1:11])))
         $fatal(1, "ts_fill: the page tests at %h disagree with the sums (tin %0d, fx %0d)", pc, tin, fx);
   end

   // ---- the chunk buffer ----
   always @(posedge clk) begin
      if (reset) begin cv <= 2'b00; out <= 1'b0; drp <= 1'b0; end
      else begin
         if (kill) cv <= 2'b00;
         if (c_req && c_ack) begin
            out <= 1'b1; drp <= 1'b0; rq_a <= c_a; rq_s <= c_a[0];
            cv[c_a[0]] <= 1'b0;
         end else if (out && c_v) begin
            out <= 1'b0;
            if (!drp && !kill) begin
               cb[rq_s] <= c_data;  cv[rq_s] <= 1'b1;
               if (rq_s) ct1 <= rq_a; else ct0 <= rq_a;
            end
         end
         if (kill && out && !c_v) drp <= 1'b1;
      end
      if (!reset && c_v && !out) $fatal(1, "ts_fill: a chunk answered with no request in flight");
   end
endmodule
`default_nettype wire
