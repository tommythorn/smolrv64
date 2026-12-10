`default_nettype none
// ts_store: the trace store's read side, for out-of-context timing only (M4 of
// docs/PLAN-2026-12-08-trace-cache.md); nothing instantiates it.
//
// The store is half of the URAM column: 16 K rows of 576 bits, eight cascades of four URAM288s
// (each 4 K x 72), a row's data RL cycles after its address. Three paths are measured:
//
//   the next-row loop   row_q -> pred[row_q] -> row_d -> row_q, one cycle: the predictor is a
//                        block RAM whose address register IS row_q, read without its output
//                        register, so the loop is the RAM's clk-to-out, a mux and the address
//                        setup. Its answer goes to the URAM in the same cycle.
//   the redirect        a PC hashes into two tables (direct and skewed), each a registered block
//                        RAM read; the tags are compared a cycle later and the hit's row restarts
//                        the loop: redirect -> row_q in HL cycles.
//   the confirm         the row's own successor field, RL cycles after the address, against the
//                        prediction made for it; a mismatch restarts the loop at that successor, a
//                        cycle later (registered).
//
// Writes (a fill, a hash insert, a predictor training) are one port each, from flops.
module ts_store #(
   parameter integer RL = 4,      // URAM read latency, address register included
   parameter integer RB = 14,     // row address bits: 16 K rows
   parameter integer HB = 13,     // hash table index bits: 8 K entries per table
   parameter integer TW = 30      // hash tag bits
) (
   input  wire              clk,
   input  wire              hold,          // the consumer takes no row this cycle
   // a redirect: the PC whose trace to fetch
   input  wire              redir,
   input  wire [63:0]       redir_pc,
   // fill: a row of the ring
   input  wire              fw_en,
   input  wire [RB-1:0]     fw_row,
   input  wire [575:0]      fw_data,
   // hash insert
   input  wire              hw_en,
   input  wire              hw_skew,
   input  wire [HB-1:0]     hw_idx,
   input  wire [TW+RB:0]    hw_ent,        // {valid, tag, row}
   // predictor training
   input  wire              pw_en,
   input  wire [RB-1:0]     pw_row,
   input  wire [RB:0]       pw_next,       // {valid, next row}
   output wire              rd_v,          // rd_data is the row fetched RL cycles ago, and it was predicted right
   output wire [575:0]      rd_data,
   output reg               miss           // a redirect hit neither table
);
   // ---- the redirect: PC -> {direct, skewed} index and tag, registered ----
   reg  [63:0]       rpc;
   reg  [1:0]        rv;                   // the redirect's progress: index, read
   always @(posedge clk) begin
      rpc <= redir_pc;
      rv  <= {rv[0], redir};
   end
   wire [HB-1:0] ix_d = rpc[HB:1] ^ rpc[2*HB:HB+1];
   wire [HB-1:0] ix_s = rpc[HB:1] ^ {rpc[2*HB-1:HB+1], rpc[2*HB]} ^ rpc[3*HB:2*HB+1];
   wire [TW-1:0] tag  = rpc[TW:1] ^ rpc[63:64-TW];
   reg  [TW-1:0] tag_q;
   always @(posedge clk) if (rv[0]) tag_q <= tag;

   (* ram_style = "block" *) reg [TW+RB:0] h_d [0:(1 << HB) - 1];
   (* ram_style = "block" *) reg [TW+RB:0] h_s [0:(1 << HB) - 1];
   reg  [TW+RB:0] e_d, e_s;
   always @(posedge clk) begin
      if (hw_en && !hw_skew) h_d[hw_idx] <= hw_ent;
      if (rv[0]) e_d <= h_d[ix_d];
   end
   always @(posedge clk) begin
      if (hw_en && hw_skew) h_s[hw_idx] <= hw_ent;
      if (rv[0]) e_s <= h_s[ix_s];
   end
   wire          hit_d = e_d[TW+RB] && e_d[TW+RB-1:RB] == tag_q;
   wire          hit_s = e_s[TW+RB] && e_s[TW+RB-1:RB] == tag_q;
   reg           h_v;
   reg  [RB-1:0] h_row;
   always @(posedge clk) begin
      h_v   <= rv[1] && (hit_d || hit_s);
      h_row <= hit_d ? e_d[RB-1:0] : e_s[RB-1:0];
      miss  <= rv[1] && !hit_d && !hit_s;
   end

   // ---- the next-row loop ----
   reg  [RB-1:0] row_q;                    // the row being read
   reg           run;                      // the loop is following a predicted chain
   (* ram_style = "block" *) reg [RB:0] pred [0:(1 << RB) - 1];
   reg  [RB:0]   nx;                       // pred[row_q]: the block RAM's read of row_d, no output register
   reg           fix_v;                    // the confirm's restart
   reg  [RB-1:0] fix_row;
   wire [RB-1:0] row_d = h_v ? h_row : fix_v ? fix_row : (hold || !nx[RB]) ? row_q : nx[RB-1:0];
   always @(posedge clk) begin
      if (pw_en) pred[pw_row] <= pw_next;
      nx    <= pred[row_d];
      row_q <= row_d;
      run   <= h_v || fix_v || (run && (hold || nx[RB]));
   end

   // ---- the store: RL cycles from row_d's register to the data ----
   reg  [RL-1:0]  sv;                      // a row in flight
   reg  [RB-1:0]  sp [0:RL-1];             // row_d of the last RL cycles: sp[RL-1] is being returned, sp[RL-2] was predicted next
   integer i;
   always @(posedge clk) begin
      sv    <= {sv[RL-2:0], run && !hold && !fix_v && !h_v};
      sp[0] <= row_d;
      for (i = 1; i < RL; i = i + 1) sp[i] <= sp[i-1];
   end
   reg  [RB-1:0] raddr;
   always @(posedge clk) raddr <= row_d;
   wire [575:0] q;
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

   // ---- the confirm: the row's successor field (bits RB-1:0 here) against its prediction ----
   wire ok = q[RB-1:0] == sp[RL-2];
   always @(posedge clk) begin
      fix_v   <= sv[RL-1] && !ok;
      fix_row <= q[RB-1:0];
   end
   assign rd_v    = sv[RL-1] && ok;
   assign rd_data = q;
endmodule
`default_nettype wire
