`default_nettype none
// THE VECTOR FILE: NR registers of 128 bits in LUTRAM, NRD asynchronous reads, and two landings a core
// cycle through its one write port, which clk2x clocks (twice clk, its edges on clk's: a BUFGCE_DIV of
// the same source on the same clock root). Landing 0 writes on the clk2x edge that is clk's, ending the
// cycle it is held in, as a write on clk would; landing 1 on the edge between, half a cycle earlier. A
// read of landing 1's register in its landing's cycle sees the old value or the new one, and its
// reader takes the landing's own register instead (the core's bypass); a read of any other register
// does not move (a LUTRAM write changes its address's cells alone). So a clk2x -> clk path out of the
// file has a core cycle (smolrv64_shell.xdc). One register is never both landings' in a cycle: rename
// gives every uop its own (asserted).
module smolrv64_vrf
  #(parameter integer NR = 64,
    parameter integer RB = 6,
    parameter integer NRD = 4)
   (input  wire               clk, clk2x,
    input  wire               reset,
    input  wire [1:0]         we,
    input  wire [2*RB-1:0]    wa,
    input  wire [2*128-1:0]   wd,
    input  wire [NRD*RB-1:0]  ra,
    output wire [NRD*128-1:0] rd);
   (* ram_style = "distributed" *) reg [127:0] m [0:NR-1];
   integer k;
   initial for (k = 0; k < NR; k = k + 1) m[k] = 128'd0;
   // the clk2x edge between clk's: tg turns over at each clk edge, ts is tg at the last clk2x edge, so
   // the two differ only after a clk edge has turned tg over and before the clk2x edge that is clk's
   reg tg = 1'b0, ts = 1'b0;
   always @(posedge clk) tg <= ~tg;
   always @(posedge clk2x) ts <= tg;
   wire mid = tg ^ ts;
   always @(posedge clk2x) if (mid ? we[1] : we[0]) m[mid ? wa[RB +: RB] : wa[0 +: RB]] <= mid ? wd[128 +: 128] : wd[0 +: 128];
   always @(posedge clk) if (!reset & we[0] & we[1] & (wa[0 +: RB] == wa[RB +: RB]))
      $fatal(1, "smolrv64_vrf: both landings write register %0d in one cycle", wa[0 +: RB]);
   genvar g;
   generate for (g = 0; g < NRD; g = g + 1) begin : rp
      assign rd[g*128 +: 128] = m[ra[g*RB +: RB]];
   end endgenerate
endmodule
`default_nettype wire
