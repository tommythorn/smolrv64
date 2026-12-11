`default_nettype none
// ts_fill: the trace store's fill side, for out-of-context area and timing and the unit bench
// (core/tb_ts_fill.v); nothing in the core instantiates it. docs/PLAN-2026-12-08-trace-cache.md, "The POR's store in RTL".
//
// From a start address it builds one row a trace: one instruction a cycle out of a two-line buffer
// (the line holding pc and the next, so a 32-bit instruction may straddle them), expanded and
// decoded by one decode slot, its uop written into the row's next slot. A trace ends at its eighth
// instruction, a jal (both successors its target), a conditional branch the predictor calls taken
// (taken: the target; not taken: the fall-through), a page's end, or an instruction the store does
// not follow (jalr, a serialising instruction, fence.i, CSR, an illegal one): stop. The row goes to
// ts_store (fw_en) with the successor the predictor chose (nx_a), where the fill goes on.
//
// A uop (62 bits): the expanded instruction without its low 11 (30), RVC, its halfword offset in the
// page (11), the trace's last (1), a fusion idiom (3, none yet), the dispatch class gc (16).
`include "smolrv64_irec.vh"
module ts_fill #(
   parameter integer VW  = 38,    // VA[38:1]
   parameter integer UW  = 62,
   parameter integer NU  = 8,
   parameter integer PCW = 64,
   parameter integer SEQW = 8,
   parameter integer PDW = 32
) (
   input  wire               clk,
   input  wire               reset,
   input  wire               fs_off,
   input  wire               vs_off,
   input  wire               start,         // build traces from start_a (the store's miss)
   input  wire [VW-1:0]      start_a,
   input  wire               kill,         // a redirect
   // lines: one request at a time, the 64-byte line at l_a
   output reg                l_req,
   output reg  [VW-6:0]      l_a,
   input  wire               l_v,
   input  wire [511:0]       l_data,
   // the direction predictor, for the conditional branch at br_a
   output wire [VW-1:0]      br_a,
   input  wire               br_taken,
   // the row
   output reg                fw_en,
   output wire [575:0]       fw_data,
   output reg  [VW-1:0]      nx_a,          // the predicted successor (valid with fw_en, unless stop)
   output reg                nx_stop
);
   localparam integer UB = NU * UW;
   localparam [2:0]   NL = NU - 1;
   reg           busy;
   reg  [VW-1:0] pc;                                      // the instruction being built
   reg  [511:0]  lb [0:1];                                // the lines at pc's line and the next
   reg  [VW-6:0] lt [0:1];
   reg  [1:0]    lv;
   reg           rq;                                      // l_req's slot: which line it fills
   reg  [2:0]    n;                                       // instructions in the row so far
   reg  [UB-1:0] row;

   // ---- the instruction at pc: halfwords h and h + 1 of the two lines ----
   // A line goes to the slot its parity names, so the two slots are 64 consecutive halfwords
   // (mod 64) and pc[5:0] indexes them directly.
   wire          sel = pc[5];                             // the slot holding pc's line
   wire [4:0]    h   = pc[4:0];
   wire [1023:0] hw  = {lb[1], lb[0]};
   wire [5:0]    hn  = pc[5:0] + 6'd1;
   wire [15:0]   lo  = hw[{pc[5:0], 4'd0} +: 16];
   wire [15:0]   hi  = hw[{hn, 4'd0} +: 16];
   wire          rvc = lo[1:0] != 2'b11;
   wire          have = lv[sel] && lt[sel] == pc[VW-1:5] && (rvc || h != 5'd31 || (lv[!sel] && lt[!sel] == pc[VW-1:5] + 1'b1));
   wire [31:0]   inst = {hi, lo};

   // ---- decode ----
   wire [`IR_RECW-1:0] rec;
   smolrv64_dslot #(.PCW(PCW), .SEQW(SEQW), .PDW(PDW)) u_dec
     (.pdet({PDW{1'b0}}), .pc({{(PCW-VW-1){1'b0}}, pc, 1'b0}), .inst(inst), .seq_in({SEQW{1'b0}}), .pk(2'd0),
      .tgt({PCW{1'b0}}), .fault_op(1'b0), .cause(4'd0), .fault_hi(1'b0), .fs_off(fs_off), .vs_off(vs_off),
      .ux({`SMOLRV64_UX_W{1'b0}}), .ul(1'b1), .vst({`SMOLRV64_VST_W{1'b0}}),
      .q_rvc(1'b0), .q_pnpc({PCW{1'b0}}), .q_illegal(1'b0), .q_mis_taken(1'b0), .q_mis_nt(1'b0), .q_gc(16'd0),
      .qrec(), .rec(rec), .imm_wide());
   `IR_DECL(d_)
   assign `IR_REC(d_) = rec;

   // ---- the trace's end and successors ----
   wire [VW-1:0] fall = pc + (d_rvc ? {{(VW-1){1'b0}}, 1'b1} : {{(VW-2){1'b0}}, 2'd2});
   wire [VW-1:0] tgt  = pc + {{(VW-31){d_imm32[31]}}, d_imm32[31:1]};
   wire          stop = d_is_jalr || d_is_serialize || d_is_fencei || d_is_csr || d_illegal;
   wire          tk   = d_is_jump || (d_is_branch && br_taken);
   wire          last = stop || tk || n == NL || fall[VW-1:11] != pc[VW-1:11];
   assign br_a = pc;
   wire [UW-1:0] uop = {d_gc, 3'd0, last, pc[10:0], d_rvc, d_insn[31:2]};
   // A uop is written into its slot in place; the row goes out the cycle after its last uop, a
   // cycle in which the fill takes no instruction.
   wire          step = busy && have && !kill && !fw_en;
   reg  [VW-1:0] s_t, s_n;                                // the row's successors
   reg           s_stop;
   reg  [2:0]    s_n1;
   assign fw_data = {s_n, s_t, s_stop, s_n1, row};

   integer k;
   always @(posedge clk) begin
      for (k = 0; k < NU; k = k + 1) if (step && n == k[2:0]) row[k*UW +: UW] <= uop;
      fw_en <= !reset && !kill && !start && step && last;
      if (reset || kill) busy <= 1'b0;
      else if (start) begin busy <= 1'b1; pc <= start_a; n <= 3'd0; end
      else if (step) begin
         if (last) begin
            s_n     <= d_is_jump ? tgt : fall;
            s_t     <= d_is_jump || d_is_branch ? tgt : fall;
            s_stop  <= stop;
            s_n1    <= n;
            nx_a    <= tk ? tgt : fall;
            nx_stop <= stop;
            n       <= 3'd0;
         end else n <= n + 1'b1;
         pc <= tk ? tgt : fall;
      end
   end

   // ---- the line buffer: keep pc's line and the next ----
   wire [VW-6:0] want0 = pc[VW-1:5], want1 = pc[VW-1:5] + 1'b1;
   wire          need0 = !(lv[sel] && lt[sel] == want0);
   wire          need1 = !(lv[!sel] && lt[!sel] == want1);
   always @(posedge clk) begin
      if (reset || kill || start) begin lv <= 2'b00; l_req <= 1'b0; end
      else if (l_req) begin
         if (l_v) begin lb[rq] <= l_data; lt[rq] <= l_a; lv[rq] <= 1'b1; l_req <= 1'b0; end
      end else if (busy && (need0 || need1)) begin
         l_req <= 1'b1;
         l_a   <= need0 ? want0 : want1;
         rq    <= need0 ? sel : !sel;
         lv[need0 ? sel : !sel] <= 1'b0;
      end
   end
endmodule
`default_nettype wire
