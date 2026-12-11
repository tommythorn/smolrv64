`default_nettype none
// ts_store: the trace store's read and fill sides, for out-of-context area and timing and the unit
// bench (core/tb_ts_store.v); nothing in the core instantiates it. docs/PLAN-2026-12-08-trace-cache.md
// is the design: 2-way set-associative blocks of eight uops, one block per URAM row, tags read in
// sequence with the rows.
//
// A trace is keyed by its start address A (VA[38:1], halfwords) and the context ctx (ASID, privilege,
// the decode-state bits). Set = A[SB-1:0] ^ A[2SB-1:SB], tag = A[VW-1:SB]: the pair gives A back, so a
// tag hit is exact. Its row is {set, way}.
//
// A row (576 bits): NU uops of UW bits, then n-1 (3), stop (1), the taken successor's A (VW), the
// not-taken successor's A (VW). A trace ending in an unconditional direct jump has both successors
// equal; one ending in an indirect jump, a trap or a serialising instruction has stop set: the core
// redirects after it.
//
//   issue    cur, the next row, goes to the URAM; pred[cur], a block RAM whose address register IS
//            cur's D input, names the row after it, one cycle later. That is the next-row loop, and it
//            predicts the way too.
//   arrive   a row's data RL cycles after its issue. Its successor's A, chosen by dir (the direction
//            predictor's answer for the branch ending this trace), starts a tag lookup.
//   confirm  a cycle after it arrives, the row is checked against the lookup its predecessor started:
//            the same row, or a restart at the lookup's row (training pred[predecessor]) or a miss.
//            The first row after a restart came from a lookup and needs no check.
//   deliver  confirmed rows wait in an FD-deep FIFO; dispatch takes uops 0-3, then 4-7 of a row.
//
// A redirect squashes everything and looks its address up. A miss stops the store and reports the
// key; the fill path builds the row and writes it (fw_en), and the core's next redirect (with
// redir_link: "the successor of the row just filled") trains the filled row's prediction.
module ts_store #(
   parameter integer RL = 3,      // URAM read latency, address register included
   parameter integer SB = 13,     // set bits: 8 K sets x 2 ways = 16 K rows
   parameter integer VW = 38,     // a trace's start address: VA[38:1]
   parameter integer CW = 19,     // context: ASID 16, privilege, FS and VS off
   parameter integer UW = 62,     // uop bits
   parameter integer NU = 8,      // uops per row
   parameter integer FD = 8       // delivery FIFO rows
) (
   input  wire               clk,
   input  wire               reset,
   input  wire [CW-1:0]      ctx,
   // a redirect: the address whose trace to fetch
   input  wire               redir,
   input  wire [VW-1:0]      redir_a,
   input  wire               redir_link,    // redir_a is the successor of the row just filled
   // the direction of the trace-ending branch of the row arriving now (ar_v)
   output wire               ar_v,
   input  wire               dir,
   // a miss: the store waits for the fill or a redirect
   output reg                miss,
   output reg  [VW-1:0]      miss_a,
   // fill: the row for the last miss
   input  wire               fw_en,
   input  wire [575:0]       fw_data,
   // delivery, four uops at a time
   output wire               u_v,
   output wire [4*UW-1:0]    u_uops,
   output wire [1:0]         u_n1,          // uops valid - 1
   output wire               u_first,       // uops 0-3 of a trace
   output wire               u_last,        // the trace's last uops
   output wire [VW-1:0]      u_a,           // the trace's start address
   input  wire               u_take
);
   localparam integer TG = VW - SB;                       // tag bits
   localparam integer RB = SB + 1;                        // row bits: {set, way}
   localparam integer EW = 1 + CW + TG;                   // a tag entry: {valid, ctx, tag}
   localparam integer UB = NU * UW;                       // 496
   localparam integer DW = VW + 3 + UB;                   // a FIFO entry: {start, n-1, uops}
   localparam integer FB = $clog2(FD);

   /* verilator lint_off UNUSEDSIGNAL */   // the set is the low 2*SB bits folded; the tag holds all of them
   function [SB-1:0] set_of(input [VW-1:0] a); set_of = a[SB-1:0] ^ a[2*SB-1:SB]; endfunction
   /* verilator lint_on UNUSEDSIGNAL */

   // ---- the row's fields ----
   wire [575:0]  q;                                       // the URAM's data, RL cycles after the issue
   wire [2:0]    q_n1  = q[UB+2:UB];
   wire          q_stop = q[UB+3];
   wire [VW-1:0] q_at  = q[UB+4+VW-1:UB+4];
   wire [VW-1:0] q_an  = q[UB+4+2*VW-1:UB+4+VW];

   // ---- issue state ----
   reg  [RB-1:0] cur;                                     // the next row to issue
   reg           cv, cur_head;
   reg  [VW-1:0] head_a;                                  // the first row after a restart: its start address
   reg  [RB:0]   nx;                                      // pred[cur]: {valid, row}

   // ---- in flight: issued rows, RL stages ----
   reg  [RL-1:0] sv;                                      // a row in flight
   reg  [RL-1:0] sh;                                      // it is the first row after a restart
   reg  [RB-1:0] sp [0:RL-1];                             // its row
   wire          squash;                                  // a confirm failed: every younger row dies
   assign ar_v   = sv[RL-1] && !squash && !redir;

   // ---- the tag lookup: L0 request, L1 tag RAMs read, then ex ----
   wire          lk_int = ar_v && !q_stop;                // the arriving row's successor
   wire [VW-1:0] l0_a   = redir ? redir_a : dir ? q_at : q_an;
   reg           l1_v, l1_train;
   reg  [VW-1:0] l1_a;
   reg  [RB-1:0] l1_prev;
   reg  [RB-1:0] last_fill;
   (* ram_style = "block" *) reg [EW-1:0] tag0 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg [EW-1:0] tag1 [0:(1 << SB) - 1];
   (* ram_style = "block" *) reg          lru  [0:(1 << SB) - 1];   // the way to replace
   reg  [EW-1:0] e0, e1;
   reg           e_lru;
   integer z;
   initial for (z = 0; z < (1 << SB); z = z + 1) begin tag0[z] = {EW{1'b0}}; tag1[z] = {EW{1'b0}}; lru[z] = 1'b0; end
   always @(posedge clk) begin
      e0    <= tag0[set_of(l0_a)];
      e1    <= tag1[set_of(l0_a)];
      e_lru <= lru[set_of(l0_a)];
   end
   wire [EW-1:0] key = {1'b1, ctx, l1_a[VW-1:SB]};
   wire          h0  = e0 == key;
   wire          h1  = e1 == key;
   wire          vic = !e0[EW-1] ? 1'b0 : !e1[EW-1] ? 1'b1 : e_lru;

   // ex: the lookup's answer, waiting for the row it confirms (or for nothing to be in flight)
   reg           ex_v, ex_hit, ex_train, ex_vic;
   reg  [VW-1:0] ex_a;
   reg  [RB-1:0] ex_row, ex_prev;

   // ---- confirm: the arrived row, a cycle later ----
   reg           qd_v, qd_head;
   reg  [RB-1:0] qd_row;
   reg  [VW-1:0] qd_a;                                    // a head row's start address
   reg  [2:0]    qd_n1;
   reg  [UB-1:0] qd_u;
   wire          qd_ok  = qd_head || (ex_v && ex_hit && ex_row == qd_row);
   assign squash        = qd_v && !qd_ok;
   wire          push   = qd_v && qd_ok;
   wire          idle   = sv == 0 && !qd_v && !cv;        // nothing issued or waiting to be
   wire          ex_act = ex_v && (squash || idle) && !redir;           // no row matched: act on ex
   wire          use_ex = ex_v && (squash || idle || (push && !qd_head));
   wire          restart = ex_act && ex_hit;
   wire          lk_miss = ex_act && !ex_hit;

   // ---- issue ----
   (* ram_style = "block" *) reg [RB:0] pred [0:(1 << RB) - 1];
   initial for (z = 0; z < (1 << RB); z = z + 1) pred[z] = {(RB+1){1'b0}};
   reg  [FB:0]   f_cnt;
   integer       k, inflight;
   always @* begin
      inflight = 0;
      for (k = 0; k < RL; k = k + 1) inflight = inflight + {31'd0, sv[k]};
   end
   wire          credit = {{(31-FB){1'b0}}, f_cnt} + inflight + {31'd0, qd_v} < FD;
   wire          iss    = cv && credit && !squash && !redir;
   wire [RB-1:0] cur_d  = restart ? ex_row : iss ? nx[RB-1:0] : cur;
   wire          cv_d   = restart || (cv && !squash && !redir && !(iss && !nx[RB]));
   always @(posedge clk) begin
      nx       <= pred[cur_d];
      cur      <= cur_d;
      cv       <= !reset && cv_d;
      cur_head <= restart || (cur_head && !iss);
      if (restart) head_a <= ex_a;
   end

   // ---- the rows: RL cycles from the issue to the data ----
   reg  [RB-1:0] raddr;
   integer i;
   always @(posedge clk) begin
      raddr <= cur;
      sv    <= reset || squash || redir ? {RL{1'b0}} : {sv[RL-2:0], iss};
      sh    <= {sh[RL-2:0], cur_head};
      sp[0] <= cur;
      for (i = 1; i < RL; i = i + 1) sp[i] <= sp[i-1];
   end

   // the fill's row and its tag
   reg           mp;                                      // a miss waits for its fill
   reg  [SB-1:0] mp_set;
   reg  [EW-1:0] mp_key;
   reg           mp_way, mp_train;
   reg  [RB-1:0] mp_prev;
   wire [RB-1:0] fw_row = {mp_set, mp_way};
`ifdef SYNTHESIS
   xpm_memory_sdpram #(
      .ADDR_WIDTH_A        ( RB ),
      .ADDR_WIDTH_B        ( RB ),
      .AUTO_SLEEP_TIME     ( 0 ),
      .BYTE_WRITE_WIDTH_A  ( 576 ),
      .CASCADE_HEIGHT      ( 4 ),
      .CLOCKING_MODE       ( "common_clock" ),
      .ECC_MODE            ( "no_ecc" ),
      .MEMORY_INIT_FILE    ( "none" ),
      .MEMORY_INIT_PARAM   ( "" ),
      .MEMORY_OPTIMIZATION ( "true" ),
      .MEMORY_PRIMITIVE    ( "ultra" ),
      .MEMORY_SIZE         ( 576 * (1 << RB) ),
      .MESSAGE_CONTROL     ( 0 ),
      .READ_DATA_WIDTH_B   ( 576 ),
      .READ_LATENCY_B      ( RL - 1 ),
      .READ_RESET_VALUE_B  ( "0" ),
      .RST_MODE_A          ( "SYNC" ),
      .RST_MODE_B          ( "SYNC" ),
      .SIM_ASSERT_CHK      ( 0 ),
      .USE_EMBEDDED_CONSTRAINT( 0 ),
      .USE_MEM_INIT        ( 0 ),
      .WAKEUP_TIME         ( "disable_sleep" ),
      .WRITE_DATA_WIDTH_A  ( 576 ),
      .WRITE_MODE_B        ( "read_first" )
   ) u_rows (
      .dbiterrb       ( ),
      .doutb          ( q ),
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
   reg [575:0] rows [0:(1 << RB) - 1];
   reg [575:0] qp   [0:RL-2];
   always @(posedge clk) begin
      if (fw_en) rows[fw_row] <= fw_data;
      qp[0] <= rows[raddr];
      for (i = 1; i < RL - 1; i = i + 1) qp[i] <= qp[i-1];
   end
   assign q = qp[RL-2];
`endif

   // ---- the lookup pipeline, confirm and miss ----
   always @(posedge clk) begin
      l1_v     <= !reset && (redir || (lk_int && !squash));
      l1_a     <= l0_a;
      l1_train <= redir ? redir_link : 1'b1;
      l1_prev  <= redir ? last_fill : sp[RL-1];
      if (reset || redir || squash || use_ex) ex_v <= 1'b0;
      if (l1_v && !redir && !squash) begin
         ex_v     <= 1'b1;
         ex_hit   <= h0 || h1;
         ex_row   <= {set_of(l1_a), h1};
         ex_vic   <= vic;
         ex_a     <= l1_a;
         ex_train <= l1_train;
         ex_prev  <= l1_prev;
      end
      qd_v    <= !reset && ar_v;
      qd_head <= sh[RL-1];
      qd_row  <= sp[RL-1];
      qd_n1   <= q_n1;
      qd_u    <= q[UB-1:0];
      qd_a    <= head_a;
      miss    <= lk_miss;
      if (lk_miss) begin
         miss_a <= ex_a;
         mp_set <= set_of(ex_a);
         mp_key <= {1'b1, ctx, ex_a[VW-1:SB]};
         mp_way <= ex_vic;
         mp_train <= ex_train;
         mp_prev  <= ex_prev;
      end
      mp <= !reset && !redir && (lk_miss || (mp && !fw_en));
      if (fw_en) last_fill <= fw_row;
      if (fw_en && !mp) $fatal(1, "ts_store: a fill with no miss waiting for it");
   end
   // one write port each
   always @(posedge clk) if (fw_en && !mp_way) tag0[mp_set] <= mp_key;
   always @(posedge clk) if (fw_en &&  mp_way) tag1[mp_set] <= mp_key;
   wire          lru_we = fw_en || (l1_v && (h0 || h1));
   wire [SB-1:0] lru_ix = fw_en ? mp_set : set_of(l1_a);
   wire          lru_d  = fw_en ? !mp_way : !h1;
   always @(posedge clk) if (lru_we) lru[lru_ix] <= lru_d;
   wire          pw_en  = fw_en ? mp_train : restart && ex_train;
   wire [RB-1:0] pw_ix  = fw_en ? mp_prev : ex_prev;
   wire [RB:0]   pw_d   = {1'b1, fw_en ? fw_row : ex_row};
   always @(posedge clk) if (pw_en) pred[pw_ix] <= pw_d;

   // ---- delivery ----
   (* ram_style = "distributed" *) reg [DW-1:0] fifo [0:FD-1];
   reg  [FB-1:0] f_wp, f_rp;
   reg           ph;                                      // uops 4-7 of the head row next
   wire [DW-1:0] fh  = fifo[f_rp];
   wire [2:0]    fn1 = fh[UB+2:UB];
   always @(posedge clk) if (push) fifo[f_wp] <= {qd_head ? qd_a : ex_a, qd_n1, qd_u};
   assign u_v     = f_cnt != 0;
   assign u_uops  = ph ? fh[UB-1:UB/2] : fh[UB/2-1:0];
   assign u_n1    = ph || !fn1[2] ? fn1[1:0] : 2'd3;
   assign u_first = !ph;
   assign u_last  = ph || !fn1[2];
   assign u_a     = fh[DW-1:UB+3];
   wire          pop = u_take && u_last;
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
      if (!reset && ex_v && l1_v && !redir && !squash && !use_ex)
         $fatal(1, "ts_store: a lookup's answer overwrote one not yet used");
   end
endmodule
`default_nettype wire
