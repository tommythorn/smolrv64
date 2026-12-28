// tb_virtio_net -- the virtio-net backend against an AXI memory model and stub engines.
//
// No system bench ever drove this device: tb_virtio has no net backend and the cosim
// forwards the board's real device writes. So the DMA engine that fetched every TX word
// with its own round trip and wrote every RX byte with its own AXI transaction shipped
// unmeasured (plan item 7, 2026-09-05). This bench posts one TX frame and one RX buffer
// the way Linux does, checks every byte and the used rings, and prints the cycles per
// frame each way at a DDR-like AXI latency, so the number is a gate, not a guess.
//
//   src/run-tb.sh (tb_virtio_net.v)   VNET-TB PASS tx=<cycles/frame> rx=<cycles/frame>
`timescale 1ns/1ps
`default_nettype none
`include "tb_rand.vh"
module tb;
   localparam QS   = 256;                 // the board's queue depth
   localparam RLAT = 28, WLAT = 15;       // DDR through the MIG, measured 2026-09-04 (mean cycles)
   localparam FLEN = 1500;                // a full-size frame
   reg clk = 0; always #3 clk = ~clk;
   reg reset = 1;

   // ---- MMIO-side configuration (what virtio_mmio would present) ----
   reg         notify = 0; reg [31:0] notify_q = 0;
   reg [63:0]  txd = 64'h1_0000_1000, txa = 64'h1_0000_2000, txu = 64'h1_0000_3000;   // TX desc / avail (driver) / used (device)
   reg [63:0]  rxd = 64'h1_0000_4000, rxa = 64'h1_0000_5000, rxu = 64'h1_0000_6000;
   reg         qready = 0; reg [7:0] status = 0;
   wire        irq;
   // ---- engines ----
   wire        tx_wr_en; wire [10:0] tx_wr_addr; wire [7:0] tx_wr_data; wire tx_send; wire [10:0] tx_send_len;
   reg         tx_busy = 0;
   reg         rx_frame_valid = 0; reg [10:0] rx_frame_len = 0;
   wire [10:0] rx_rd_addr; wire rx_frame_ack;
   reg  [7:0]  rxbuf [0:2047]; reg [7:0] rx_rd_data;                       // registered read, like eth_rx_engine's ring
   always @(posedge clk) rx_rd_data <= rxbuf[rx_rd_addr];
   reg  [7:0]  txbuf [0:2047];
   always @(posedge clk) if (tx_wr_en) txbuf[tx_wr_addr] <= tx_wr_data;
   // ---- AXI ----
   wire [2:0] awid, arid; wire [31:0] awaddr, araddr; wire [7:0] awlen, arlen; wire [2:0] awsize, arsize;
   wire [1:0] awburst, arburst; wire awlock, arlock; wire [3:0] awcache, arcache, awqos, arqos; wire [2:0] awprot, arprot;
   wire awvalid, wvalid, bready, arvalid, rready, wlast; wire [63:0] wdata; wire [7:0] wstrb;
   reg  awready = 0, wready = 0, bvalid = 0, arready = 0, rvalid = 0; reg [63:0] rdata = 0;
   wire dut_d_cv, dut_d_cr, dut_d_cw, dut_d_cs, dut_d_rv, dut_d_re;  wire [31:0] dut_d_ca;  wire [63:0] dut_d_cd, dut_d_rd;  wire [7:0] dut_d_cm;

   virtio_net #(.QUEUE_SIZE(QS)) dut (
      .clock(clk), .reset(reset),
      .queue_notify_pulse(notify), .queue_notify_value(notify_q),
      .tx_queue_num(QS), .tx_queue_ready(qready), .tx_queue_desc(txd), .tx_queue_driver(txa), .tx_queue_device(txu),
      .device_status(status), .used_buffer_interrupt(irq), .debug_dma_error_count(),
      .tx_wr_en(tx_wr_en), .tx_wr_addr(tx_wr_addr), .tx_wr_data(tx_wr_data), .tx_send(tx_send), .tx_send_len(tx_send_len),
      .tx_busy(tx_busy), .debug_tx_last_len(),
      .rx_queue_num(QS), .rx_queue_ready(qready), .rx_queue_desc(rxd), .rx_queue_driver(rxa), .rx_queue_device(rxu),
      .rx_frame_valid(rx_frame_valid), .rx_frame_len(rx_frame_len), .rx_rd_addr(rx_rd_addr), .rx_rd_data(rx_rd_data),
      .rx_frame_ack(rx_frame_ack), .debug_rx_nobuf_count(),
      .dma_cmd_valid(dut_d_cv), .dma_cmd_ready(dut_d_cr), .dma_cmd_write(dut_d_cw), .dma_cmd_stream(dut_d_cs),
      .dma_cmd_addr(dut_d_ca), .dma_cmd_wdata(dut_d_cd), .dma_cmd_wstrb(dut_d_cm),
      .dma_rsp_valid(dut_d_rv), .dma_rsp_rdata(dut_d_rd), .dma_rsp_error(dut_d_re));
   dma_master dut_dma (.clock(clk), .reset(reset),
      .cmd_valid(dut_d_cv), .cmd_ready(dut_d_cr), .cmd_write(dut_d_cw), .cmd_stream(dut_d_cs),
      .cmd_addr(dut_d_ca), .cmd_wdata(dut_d_cd), .cmd_wstrb(dut_d_cm),
      .rsp_valid(dut_d_rv), .rsp_rdata(dut_d_rd), .rsp_error(dut_d_re),
      .m_axi_awid(awid), .m_axi_awaddr(awaddr), .m_axi_awlen(awlen), .m_axi_awsize(awsize),
      .m_axi_awburst(awburst), .m_axi_awlock(awlock), .m_axi_awcache(awcache), .m_axi_awprot(awprot),
      .m_axi_awqos(awqos), .m_axi_awvalid(awvalid), .m_axi_awready(awready), .m_axi_wdata(wdata),
      .m_axi_wstrb(wstrb), .m_axi_wlast(wlast), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
      .m_axi_bid(3'd0), .m_axi_bresp(2'b00), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
      .m_axi_arid(arid), .m_axi_araddr(araddr), .m_axi_arlen(arlen), .m_axi_arsize(arsize),
      .m_axi_arburst(arburst), .m_axi_arlock(arlock), .m_axi_arcache(arcache), .m_axi_arprot(arprot),
      .m_axi_arqos(arqos), .m_axi_arvalid(arvalid), .m_axi_arready(arready), .m_axi_rid(3'd0),
      .m_axi_rdata(rdata), .m_axi_rresp(2'b00), .m_axi_rlast(rlast), .m_axi_rvalid(rvalid),
      .m_axi_rready(rready));

   // ---- AXI memory: 2 MiB of 64-bit words, one read and one write burst at a time, DDR-like latency ----
   reg [63:0] mem [0:(1<<18)-1];
   integer mi; initial for (mi = 0; mi < (1<<18); mi = mi + 1) mem[mi] = 64'hEEEE_EEEE_EEEE_EEEE;
   function [63:0] merge(input [63:0] old, input [63:0] d, input [7:0] s);
      integer b; begin merge = old; for (b = 0; b < 8; b = b + 1) if (s[b]) merge[b*8 +: 8] = d[b*8 +: 8]; end
   endfunction
   reg [31:0] wa, ra; reg [7:0] wleft, rleft; reg aw_got = 0, w_end = 0, r_busy = 0, rlast = 0;
   integer wcnt = 0, rcnt = 0;
   reg jit = 0;
   `TB_RAND(vrnd, vrs)
   function integer jitter(input integer base); begin jitter = jit ? base + ($urandom % 9) : base; end endfunction
   function jok(input dummy); begin jok = !jit || ($urandom % 3) != 0; end endfunction
   integer n_wr = 0, n_rd = 0;
   always @(posedge clk) begin
      awready <= 1'b0; wready <= 1'b0; bvalid <= 1'b0; arready <= 1'b0;
      // write: the address, its beats as they come (each one into memory), B WLAT after the last
      if (awvalid && !aw_got && !awready && jok(0)) begin wa <= awaddr; wleft <= awlen; aw_got <= 1'b1; awready <= 1'b1; end
      if (wvalid && wready) begin
         mem[wa[20:3]] <= merge(mem[wa[20:3]], wdata, wstrb); wa <= wa + 32'd8; wleft <= wleft - 8'd1;
         if (wlast != (wleft == 8'd0)) $fatal(1, "a write burst's wlast at %0d beats left", wleft);
         if (wlast) begin w_end <= 1'b1; wcnt <= jitter(WLAT); end
      end
      if (aw_got && !w_end && !(wvalid && wready && wlast) && jok(0)) wready <= 1'b1;
      if (wcnt > 1) wcnt <= wcnt - 1;
      else if (wcnt == 1) begin bvalid <= 1'b1; aw_got <= 1'b0; w_end <= 1'b0; wcnt <= 0; n_wr <= n_wr + 1; end
      // read: the address, RLAT, then the burst's beats, a gap now and then
      if (arvalid && !r_busy && !arready && jok(0)) begin arready <= 1'b1; ra <= araddr; rleft <= arlen; rcnt <= jitter(RLAT); r_busy <= 1'b1; end
      if (rvalid && rready) begin
         rvalid <= 1'b0; ra <= ra + 32'd8; rleft <= rleft - 8'd1;
         if (rleft == 8'd0) begin r_busy <= 1'b0; n_rd <= n_rd + 1; end
         else rcnt <= jok(0) ? 1 : 2;
      end
      if (rcnt > 1) rcnt <= rcnt - 1;
      else if (rcnt == 1) begin rvalid <= 1'b1; rdata <= mem[ra[20:3]]; rlast <= rleft == 8'd0; rcnt <= 0; end
      // the bench's DRAM is 2 MiB at physical 0x1_0000_0000, AXI 0x8000_0000 (src/dram_window.vh)
      if ((awvalid && awaddr[31:21] != 11'h400) || (arvalid && araddr[31:21] != 11'h400))
         $fatal(1, "DMA outside the bench's DRAM: AXI aw %h ar %h", awaddr, araddr);
   end
   // byte access helpers for the tb
   task put8(input [31:0] a, input [7:0] v);  begin mem[a[20:3]][a[2:0]*8 +: 8] = v; end endtask
   function [7:0] get8(input [31:0] a);       begin get8 = mem[a[20:3]][a[2:0]*8 +: 8]; end endfunction
   task put16(input [31:0] a, input [15:0] v); begin put8(a, v[7:0]); put8(a+1, v[15:8]); end endtask
   task put32(input [31:0] a, input [31:0] v); begin put16(a, v[15:0]); put16(a+2, v[31:16]); end endtask
   task put64(input [31:0] a, input [63:0] v); begin put32(a, v[31:0]); put32(a+4, v[63:32]); end endtask
   function [15:0] get16(input [31:0] a); begin get16 = {get8(a+1), get8(a)}; end endfunction
   function [31:0] get32(input [31:0] a); begin get32 = {get16(a+2), get16(a)}; end endfunction
   function [7:0] pat(input integer i); begin pat = i[7:0] ^ {i[11:8], 4'h5}; end endfunction
   // the TX chain cases' descriptor lengths, the 12-byte header included
   function integer chain_len(input integer k, input integer sg);
      begin
         case (k)
            0: chain_len = sg == 0 ? 12 : 60;
            1: chain_len = sg == 0 ? 12 : 1514;
            2: chain_len = sg == 0 ? 62 : 150;                    // the frame starts in the header's descriptor
            default: chain_len = sg == 0 ? 12 : sg == 1 ? 100 : 61;
         endcase
      end
   endfunction

   integer errors = 0, i, t0, tx_cyc, rx_cyc, cyc = 0;
   integer stress_len [0:3]; integer stress_key [0:3];
   always @(posedge clk) cyc <= cyc + 1;
   reg [10:0] sent_len; reg sent = 0; reg irq_seen = 0;
   always @(posedge clk) if (irq) irq_seen <= 1'b1;
   always @(posedge clk) if (tx_send) begin sent <= 1'b1; sent_len <= tx_send_len; end
   task step; begin @(posedge clk); #1; end endtask
   task chk(input cond, input [511:0] what); begin if (!cond) begin $display("FAIL %0s", what); errors = errors + 1; end end endtask

   reg [31:0] buf_tx, buf_rx; integer off, n, flen, tx_first, rx_first;
   // TX frames of every alignment and a few lengths (the first word's byte offset and the
   // last word's lane both vary), each its own descriptor and avail slot; RX buffers at
   // every byte offset, so the gathered word's head and tail strobes are all exercised.
   integer tx_len [0:7];  initial begin tx_len[0]=1500; tx_len[1]=60; tx_len[2]=61; tx_len[3]=1514; tx_len[4]=64; tx_len[5]=65; tx_len[6]=1499; tx_len[7]=200; end
   integer rx_len [0:7];  initial begin rx_len[0]=1500; rx_len[1]=60; rx_len[2]=1514; rx_len[3]=61; rx_len[4]=1000; rx_len[5]=64; rx_len[6]=1499; rx_len[7]=65; end
   initial begin
      repeat (4) step; reset = 0; repeat (2) step;
      qready = 1; status = 8'h04; step;
      put16(txa[31:0], 16'd0); put16(txa[31:0] + 2, 16'd0); put16(txu[31:0], 16'd0); put16(txu[31:0] + 2, 16'd0);
      put16(rxa[31:0], 16'd0); put16(rxa[31:0] + 2, 16'd0); put16(rxu[31:0], 16'd0); put16(rxu[31:0] + 2, 16'd0);
      tx_first = 0; rx_first = 0;
      // ================= AN EMPTY RING BEHIND A KICK: the device found the frame with an earlier kick,
      // or the kick overtook avail.idx. It looks again later. Received frames and new kicks must not
      // wait for that, and a late index must still be found. Then the driver resets the device. =====
      begin : empty_kick
         for (n = 0; n < 4; n = n + 1) begin
            buf_tx = 32'h0001_0000 + n * 32'h1000;
            for (i = 0; i < 72; i = i + 1) put8(buf_tx + i, i < 12 ? 8'h00 : pat(i + n));
            put64(txd[31:0] + n*16, {32'd1, buf_tx}); put32(txd[31:0] + n*16 + 8, 32'd72);
            put16(txd[31:0] + n*16 + 12, 16'd0); put16(txd[31:0] + n*16 + 14, 16'd0);
            put16(txa[31:0] + 4 + n*2, n[15:0]);
         end
         for (n = 0; n < 4; n = n + 1) begin                       // frames 0 and 1: a kick each; 2: a kick; 3: a late index
            sent = 0; notify_q = 1;
            if (n == 0) begin put16(txa[31:0] + 2, 16'd2); notify = 1; step; notify = 0; repeat (60) step; notify = 1; step; notify = 0; end
            if (n == 2) begin put16(txa[31:0] + 2, 16'd3); notify = 1; step; notify = 0; end
            if (n == 3) begin notify = 1; step; notify = 0; repeat (1000) step; chk(!sent, "EMPTY KICK: sent before avail.idx moved"); put16(txa[31:0] + 2, 16'd4); end
            i = 0; while (!sent && i < (n == 3 ? 70000 : 2000)) begin step; i = i + 1; end
            chk(sent, n == 3 ? "EMPTY KICK: a frame whose avail.idx was late is not sent" : "EMPTY KICK: a new kick waits");
            tx_busy = 1; repeat (20) step; tx_busy = 0; repeat (n == 0 ? 0 : 200) step;
            if (n == 1) begin                                      // the second kick has met the empty ring
               buf_rx = 32'h0002_0000;
               put64(rxd[31:0], {32'd1, buf_rx}); put32(rxd[31:0] + 8, 32'd2048); put16(rxd[31:0] + 12, 16'd2); put16(rxd[31:0] + 14, 16'd0);
               put16(rxa[31:0] + 4, 16'd0); put16(rxa[31:0] + 2, 16'd1);
               rx_frame_len = 60; rx_frame_valid = 1;
               i = 0; while (!rx_frame_ack && i < 2000) begin step; i = i + 1; end
               chk(rx_frame_ack, "EMPTY KICK: a received frame waits");
               rx_frame_valid = 0; step;
            end
         end
         status = 8'h00; repeat (100) step;
         put16(txa[31:0] + 2, 16'd0); put16(txu[31:0] + 2, 16'd0); put16(rxa[31:0] + 2, 16'd0); put16(rxu[31:0] + 2, 16'd0);
         status = 8'h04; step;
      end
      // ================= TURNS: three frames in the TX ring while received frames wait. The device
      // takes one of each in turn. Then the driver resets the device. =====
      begin : turns
         reg [5:0] order;                                          // 1: a received frame, 0: a transmitted one
         for (n = 0; n < 3; n = n + 1) begin
            buf_tx = 32'h0001_0000 + n * 32'h1000; buf_rx = 32'h0002_0000 + n * 32'h1000;
            for (i = 0; i < 72; i = i + 1) put8(buf_tx + i, i < 12 ? 8'h00 : pat(i + n));
            put64(txd[31:0] + n*16, {32'd1, buf_tx}); put32(txd[31:0] + n*16 + 8, 32'd72);
            put16(txd[31:0] + n*16 + 12, 16'd0); put16(txd[31:0] + n*16 + 14, 16'd0);
            put64(rxd[31:0] + n*16, {32'd1, buf_rx}); put32(rxd[31:0] + n*16 + 8, 32'd2048);
            put16(rxd[31:0] + n*16 + 12, 16'd2); put16(rxd[31:0] + n*16 + 14, 16'd0);
            put16(txa[31:0] + 4 + n*2, n[15:0]); put16(rxa[31:0] + 4 + n*2, n[15:0]);
         end
         put16(txa[31:0] + 2, 16'd3); put16(rxa[31:0] + 2, 16'd3);
         rx_frame_len = 60; rx_frame_valid = 1; notify_q = 1; notify = 1; step; notify = 0;
         n = 0; order = 6'd0;
         for (i = 0; n < 6 && i < 20000; i = i + 1) begin
            if (tx_send || rx_frame_ack) begin order = {order[4:0], rx_frame_ack}; n = n + 1; end
            if (tx_send) begin tx_busy = 1; repeat (20) step; tx_busy = 0; end
            step;
         end
         rx_frame_valid = 0; repeat (1000) step;
         chk(n == 6 && order == 6'b101010, "TURNS: received and transmitted frames do not alternate");
         chk(get16(txu[31:0] + 2) == 16'd3 && get16(rxu[31:0] + 2) == 16'd3, "TURNS: used.idx");
         status = 8'h00; repeat (100) step;
         put16(txa[31:0] + 2, 16'd0); put16(txu[31:0] + 2, 16'd0); put16(rxa[31:0] + 2, 16'd0); put16(rxu[31:0] + 2, 16'd0);
         status = 8'h04; step;
      end
      // ================= TX =================
      for (n = 0; n < 8; n = n + 1) begin
         flen = tx_len[n]; off = n;                                        // desc payload at offset n
         buf_tx = 32'h0001_0000 + n * 32'h1000 + off;
         for (i = 0; i < 12; i = i + 1) put8(buf_tx + i, 8'h00);           // virtio_net_hdr_v1
         for (i = 0; i < flen; i = i + 1) put8(buf_tx + 12 + i, pat(i + n));
         put64(txd[31:0] + n*16,      {32'd1, buf_tx});                   // desc[n]
         put32(txd[31:0] + n*16 + 8,  32'd12 + flen);
         put16(txd[31:0] + n*16 + 12, 16'd0); put16(txd[31:0] + n*16 + 14, 16'd0);
         put16(txa[31:0] + 4 + n*2, n[15:0]);                              // avail.ring[n] = desc n
         put16(txa[31:0] + 2, n[15:0] + 16'd1);                            // avail.idx
         for (i = 0; i < 2048; i = i + 1) txbuf[i] = 8'hEE;
         sent = 0; t0 = cyc; notify = 1; notify_q = 1; step; notify = 0;
         i = 0; while (!sent && i < 400000) begin step; i = i + 1; end
         chk(sent, "TX: no tx_send");
         if (n == 0) tx_cyc = cyc - t0;
         chk(sent_len == flen, "TX: send length");
         for (i = 0; i < flen; i = i + 1) if (txbuf[i] !== pat(i + n)) begin errors = errors + 1; if (errors < 6) $display("FAIL TX case %0d byte %0d: %h want %h", n, i, txbuf[i], pat(i + n)); end
         chk(txbuf[flen] == 8'hEE, "TX: wrote past the frame");
         tx_busy = 1; repeat (20) step; tx_busy = 0;
         i = 0; while (get16(txu[31:0] + 2) != n[15:0] + 16'd1 && i < 4000) begin step; i = i + 1; end
         chk(get16(txu[31:0] + 2) == n[15:0] + 16'd1, "TX: used.idx");
         chk(get32(txu[31:0] + 4 + n*8) == n, "TX: used.ring[n].id");
         repeat (4) step;
      end
      // ================= TX chains: the header in a descriptor of its own (what Linux sends
      // when it cannot push the header in front of the frame, e.g. a cloned skb), a frame
      // that starts in the header's descriptor, and one split three ways. =================
      begin : chains
         integer k, sg, nsg, pos, dl, di;
         for (k = 0; k < 4; k = k + 1) begin
            nsg = k == 3 ? 3 : 2; flen = -12;
            for (sg = 0; sg < nsg; sg = sg + 1) flen = flen + chain_len(k, sg);
            pos = 0;
            for (sg = 0; sg < nsg; sg = sg + 1) begin
               dl = chain_len(k, sg); di = 16 + 4*k + sg;
               buf_tx = 32'h0003_0000 + k * 32'h1000 + sg * 32'h800 + k + 3*sg;
               for (i = 0; i < dl; i = i + 1) put8(buf_tx + i, pos + i < 12 ? 8'h00 : pat(pos + i - 12 + 40 + k));
               put64(txd[31:0] + di*16, {32'd1, buf_tx});
               put32(txd[31:0] + di*16 + 8, dl);
               put16(txd[31:0] + di*16 + 12, sg < nsg - 1 ? 16'd1 : 16'd0);   // VIRTQ_DESC_F_NEXT
               put16(txd[31:0] + di*16 + 14, di + 1);
               pos = pos + dl;
            end
            put16(txa[31:0] + 4 + (8 + k)*2, 16 + 4*k);                      // avail.ring: the chain's head
            put16(txa[31:0] + 2, 9 + k);
            for (i = 0; i < 2048; i = i + 1) txbuf[i] = 8'hEE;
            sent = 0; notify = 1; notify_q = 1; step; notify = 0;
            i = 0; while (!sent && i < 400000) begin step; i = i + 1; end
            chk(sent, "TX chain: no tx_send");
            chk(sent_len == flen, "TX chain: send length");
            for (i = 0; i < flen; i = i + 1) if (txbuf[i] !== pat(i + 40 + k)) begin errors = errors + 1; if (errors < 6) $display("FAIL TX chain %0d byte %0d: %h want %h", k, i, txbuf[i], pat(i + 40 + k)); end
            chk(txbuf[flen] == 8'hEE, "TX chain: wrote past the frame");
            tx_busy = 1; repeat (20) step; tx_busy = 0;
            i = 0; while (get16(txu[31:0] + 2) != 9 + k && i < 4000) begin step; i = i + 1; end
            chk(get16(txu[31:0] + 2) == 9 + k, "TX chain: used.idx");
            chk(get32(txu[31:0] + 4 + (8 + k)*8) == 16 + 4*k, "TX chain: used.ring id is the chain's head");
            repeat (4) step;
         end
      end
      // ================= RX =================
      for (n = 0; n < 8; n = n + 1) begin
         flen = rx_len[n]; off = n;
         buf_rx = 32'h0002_0000 + n * 32'h1000 + off;
         for (i = -8; i < 12 + flen + 8; i = i + 1) put8(buf_rx + i, 8'hA5);   // sentinel around and inside
         put64(rxd[31:0] + n*16, {32'd1, buf_rx}); put32(rxd[31:0] + n*16 + 8, 32'd2048);
         put16(rxd[31:0] + n*16 + 12, 16'd2); put16(rxd[31:0] + n*16 + 14, 16'd0);   // VIRTQ_DESC_F_WRITE
         put16(rxa[31:0] + 4 + n*2, n[15:0]); put16(rxa[31:0] + 2, n[15:0] + 16'd1);
         for (i = 0; i < flen; i = i + 1) rxbuf[i] = pat(i + 77 + n);
         rx_frame_len = flen; t0 = cyc; rx_frame_valid = 1;
         i = 0; while (!rx_frame_ack && i < 400000) begin step; i = i + 1; end
         chk(rx_frame_ack, "RX: no frame_ack");
         if (n == 0) rx_cyc = cyc - t0;
         rx_frame_valid = 0; step;
         for (i = 0; i < 12; i = i + 1) if (get8(buf_rx + i) !== (i == 10 ? 8'h01 : 8'h00)) begin errors = errors + 1; if (errors < 6) $display("FAIL RX case %0d hdr byte %0d: %h", n, i, get8(buf_rx + i)); end
         for (i = 0; i < flen; i = i + 1) if (get8(buf_rx + 12 + i) !== pat(i + 77 + n)) begin errors = errors + 1; if (errors < 6) $display("FAIL RX case %0d byte %0d: %h want %h", n, i, get8(buf_rx + 12 + i), pat(i + 77 + n)); end
         for (i = 1; i <= 8; i = i + 1) begin
            chk(get8(buf_rx - i) == 8'hA5, "RX: wrote below the buffer");
            chk(get8(buf_rx + 12 + flen + i - 1) == 8'hA5, "RX: wrote past the frame");
         end
         i = 0; while (get16(rxu[31:0] + 2) != n[15:0] + 16'd1 && i < 4000) begin step; i = i + 1; end
         chk(get16(rxu[31:0] + 2) == n[15:0] + 16'd1, "RX: used.idx");
         chk(get32(rxu[31:0] + 4 + n*8) == n, "RX: used.ring[n].id");
         chk(get32(rxu[31:0] + 8 + n*8) == 32'd12 + flen, "RX: used.ring[n].len");
         repeat (4) step;
      end
      // ================= STRESS: 200 frames, random direction, length and alignment, with
      // the AXI slave's AW/W/R timing jittered, RX buffers posted one at a time and sometimes
      // not at all (the drop path), TX batches of up to 3 descriptors per notify. ==========
      begin : stress
         integer q, tn, rn, nb, b, dir, want_drop;
         reg [31:0] ba;
         vrs = `TB_SEED(7); tn = 12; rn = 8;                                // avail/used indices continue from the directed cases
         for (q = 0; q < 200; q = q + 1) begin
            dir = vrnd(0) % 2;
            jit = 1;
            if (dir == 0) begin                                       // ---- TX, 1..3 descriptors in one notify
               nb = 1 + (vrnd(0) % 3);
               for (b = 0; b < nb; b = b + 1) begin
                  flen = 14 + (vrnd(0) % 1501);
                  off  = vrnd(0) % 8;
                  ba = 32'h0004_0000 + ((tn + b) % 64) * 32'h1000 + off;
                  for (i = 0; i < 12; i = i + 1) put8(ba + i, 8'h00);
                  for (i = 0; i < flen; i = i + 1) put8(ba + 12 + i, pat(i + tn + b));
                  put64(txd[31:0] + ((tn + b) % QS)*16, {32'd1, ba}); put32(txd[31:0] + ((tn + b) % QS)*16 + 8, 32'd12 + flen);
                  put16(txd[31:0] + ((tn + b) % QS)*16 + 12, 16'd0); put16(txd[31:0] + ((tn + b) % QS)*16 + 14, 16'd0);
                  put16(txa[31:0] + 4 + ((tn + b) % QS)*2, ((tn + b) % QS));
                  stress_len[b] = flen; stress_key[b] = tn + b;
               end
               put16(txa[31:0] + 2, (tn + nb));
               notify = 1; notify_q = 1; step; notify = 0;
               for (b = 0; b < nb; b = b + 1) begin
                  for (i = 0; i < 2048; i = i + 1) txbuf[i] = 8'hEE;
                  sent = 0; i = 0; while (!sent && i < 400000) begin step; i = i + 1; end
                  chk(sent, "STRESS TX: no tx_send");
                  chk(sent_len == stress_len[b], "STRESS TX: send length");
                  for (i = 0; i < stress_len[b]; i = i + 1) if (txbuf[i] !== pat(i + stress_key[b])) begin errors = errors + 1; if (errors < 8) $display("FAIL STRESS TX frame %0d byte %0d: %h want %h", tn + b, i, txbuf[i], pat(i + stress_key[b])); end
                  chk(txbuf[stress_len[b]] == 8'hEE, "STRESS TX: wrote past the frame");
                  tx_busy = 1; repeat (3 + (vrnd(0) % 40)) step; tx_busy = 0;
               end
               i = 0; while (get16(txu[31:0] + 2) != ((tn + nb) & 16'hFFFF) && i < 8000) begin step; i = i + 1; end
               chk(get16(txu[31:0] + 2) == ((tn + nb) & 16'hFFFF), "STRESS TX: used.idx");
               tn = tn + nb;
            end else begin                                            // ---- RX, one frame; sometimes no buffer
               flen = 14 + (vrnd(0) % 1501);
               off  = vrnd(0) % 8;
               want_drop = (vrnd(0) % 8) == 0;
               ba = 32'h0008_0000 + (rn % 64) * 32'h1000 + off;
               for (i = -8; i < 12 + flen + 8; i = i + 1) put8(ba + i, 8'hA5);
               if (!want_drop) begin
                  put64(rxd[31:0] + (rn % QS)*16, {32'd1, ba}); put32(rxd[31:0] + (rn % QS)*16 + 8, 32'd2048);
                  put16(rxd[31:0] + (rn % QS)*16 + 12, 16'd2); put16(rxd[31:0] + (rn % QS)*16 + 14, 16'd0);
                  put16(rxa[31:0] + 4 + (rn % QS)*2, (rn % QS)); put16(rxa[31:0] + 2, (rn + 1));
               end
               for (i = 0; i < flen; i = i + 1) rxbuf[i] = pat(i + 3 * rn + 5);
               rx_frame_len = flen; rx_frame_valid = 1;
               i = 0; while (!rx_frame_ack && i < 400000) begin step; i = i + 1; end
               chk(rx_frame_ack, "STRESS RX: no frame_ack");
               rx_frame_valid = 0; step;
               if (want_drop) begin
                  for (i = -8; i < 12 + flen + 8; i = i + 1) chk(get8(ba + i) == 8'hA5, "STRESS RX: a dropped frame wrote memory");
                  chk(get16(rxu[31:0] + 2) == (rn & 16'hFFFF), "STRESS RX: used.idx moved on a drop");
               end else begin
                  for (i = 0; i < 12; i = i + 1) if (get8(ba + i) !== (i == 10 ? 8'h01 : 8'h00)) begin errors = errors + 1; if (errors < 8) $display("FAIL STRESS RX frame %0d hdr byte %0d: %h", rn, i, get8(ba + i)); end
                  for (i = 0; i < flen; i = i + 1) if (get8(ba + 12 + i) !== pat(i + 3 * rn + 5)) begin errors = errors + 1; if (errors < 8) $display("FAIL STRESS RX frame %0d byte %0d: %h want %h", rn, i, get8(ba + 12 + i), pat(i + 3 * rn + 5)); end
                  for (i = 1; i <= 8; i = i + 1) begin chk(get8(ba - i) == 8'hA5, "STRESS RX: wrote below"); chk(get8(ba + 12 + flen + i - 1) == 8'hA5, "STRESS RX: wrote past"); end
                  i = 0; while (get16(rxu[31:0] + 2) != ((rn + 1) & 16'hFFFF) && i < 8000) begin step; i = i + 1; end
                  chk(get16(rxu[31:0] + 2) == ((rn + 1) & 16'hFFFF), "STRESS RX: used.idx");
                  chk(get32(rxu[31:0] + 8 + (rn % QS)*8) == 32'd12 + flen, "STRESS RX: used len");
                  rn = rn + 1;
               end
            end
         end
         $display("VNET-TB stress: %0d frames, %0d errors", q, errors);
      end
      // ================= NOTIFICATION SUPPRESSION: the flag the driver toggles while a frame
      // is in flight must be the one the device acts on -- read after used.idx, not before.
      begin : suppression
         reg [31:0] ba; integer rn2;
         rn2 = get16(rxu[31:0] + 2);                                     // the next RX slot
         // (a) NO_INTERRUPT set when the frame arrives, cleared while it is being written: interrupt expected
         ba = 32'h0009_0000;
         put64(rxd[31:0] + (rn2 % QS)*16, {32'd1, ba}); put32(rxd[31:0] + (rn2 % QS)*16 + 8, 32'd2048);
         put16(rxd[31:0] + (rn2 % QS)*16 + 12, 16'd2); put16(rxd[31:0] + (rn2 % QS)*16 + 14, 16'd0);
         put16(rxa[31:0] + 4 + (rn2 % QS)*2, (rn2 % QS)); put16(rxa[31:0] + 2, (rn2 + 1));
         put16(rxa[31:0], 16'd1);                                        // NO_INTERRUPT
         for (i = 0; i < 1500; i = i + 1) rxbuf[i] = pat(i);
         irq_seen = 0; rx_frame_len = 1500; rx_frame_valid = 1;
         repeat (400) step;                                              // the device has read the flags and is streaming
         put16(rxa[31:0], 16'd0);                                        // the driver re-arms
         i = 0; while (!rx_frame_ack && i < 400000) begin step; i = i + 1; end
         rx_frame_valid = 0; repeat (4) step;
         chk(irq_seen, "SUPPRESSION: the driver re-armed during delivery and got no interrupt (flag sampled too early)");
         // (b) enabled when the frame arrives, NO_INTERRUPT set while it is written: no interrupt
         rn2 = rn2 + 1;
         put64(rxd[31:0] + (rn2 % QS)*16, {32'd1, ba}); put32(rxd[31:0] + (rn2 % QS)*16 + 8, 32'd2048);
         put16(rxd[31:0] + (rn2 % QS)*16 + 12, 16'd2); put16(rxd[31:0] + (rn2 % QS)*16 + 14, 16'd0);
         put16(rxa[31:0] + 4 + (rn2 % QS)*2, (rn2 % QS)); put16(rxa[31:0] + 2, (rn2 + 1));
         put16(rxa[31:0], 16'd0);
         irq_seen = 0; rx_frame_valid = 1;
         repeat (400) step;
         put16(rxa[31:0], 16'd1);                                        // the driver suppresses
         i = 0; while (!rx_frame_ack && i < 400000) begin step; i = i + 1; end
         rx_frame_valid = 0; repeat (4) step;
         chk(!irq_seen, "SUPPRESSION: interrupt raised although the driver suppressed it during delivery");
         put16(rxa[31:0], 16'd0);
      end
      $display("VNET-TB tx=%0d rx=%0d cycles per %0d-byte frame (8 TX + 4 TX chains + 8 RX cases, every alignment; RLAT=%0d WLAT=%0d)",
               tx_cyc, rx_cyc, FLEN, RLAT, WLAT);
      if (errors == 0) $display("VNET-TB PASS"); else begin $display("VNET-TB FAIL (%0d errors)", errors); $fatal(1, "tb_virtio_net FAILED"); end
      $finish;
   end
endmodule
`default_nettype wire
