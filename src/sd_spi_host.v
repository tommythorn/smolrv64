`timescale 1ns / 1ps
`default_nettype none

// SPI-mode SD host controller. Same block interface as sd_host.v (the native
// controller), so virtio_blk can use either — but this one speaks SD over SPI,
// which is what the board's socket is proven to support (the monitor SL command
// boots from it). Modelled directly on workloads/monitor/monitor.c.
//
//   - issue:  pulse req_valid with req_write/req_sector
//   - done:   one-cycle done (or error); busy high meanwhile
//   - data:   512-byte block buffer (64 x 64-bit LE words), caller-addressed
//             while !busy
//   - ready:  rises once init (CMD0/8/ACMD41/CMD58/CMD9) completes
//
// SPI mode 0 (CPOL=0, CPHA=0): MOSI changes on the falling SCK edge, MISO is
// sampled on the rising edge. CS (cs_n) is active-low. SCK is slow (<=400 kHz)
// for init, then fast for transfers.
module sd_spi_host #(
    parameter [15:0] SLOW_HALF  = 16'd416,   // SCK half-period in core clocks-1
    parameter [15:0] FAST_HALF  = 16'd12,    //   (~400 kHz / ~12 MHz @ 333 MHz)
    parameter [15:0] INIT_BYTES = 16'd10,    // idle bytes (CS high) before CMD0
    parameter [15:0] FLUSH_BYTES= 16'd520    // 0xFF bytes with CS low before them: a pending block drains or completes
) (
    input  wire        clock,
    input  wire        reset,

    // Runtime transfer-clock override (SCK half-period in core clocks - 1);
    // 0 = use the FAST_HALF parameter. Lets the speed be tuned over MMIO.
    input  wire [15:0] fast_half,

    input  wire        req_valid,
    input  wire        req_write,
    input  wire [31:0] req_sector,
    input  wire        req_last,    // 1 = last (or only) block of a contiguous run;
                                    // a run of >1 block uses CMD18/CMD25 multi-block
    output wire        busy,
    output reg         done,
    output reg         error,
    output reg         ready,
    output reg  [31:0] capacity_sectors,

    input  wire [ 5:0] buf_addr,
    input  wire [63:0] buf_wdata,
    input  wire        buf_we,
    output wire [63:0] buf_rdata,

    output reg         sck,
    output reg         mosi,
    input  wire        miso,
    output reg         cs_n,

    output wire [ 6:0] dbg_state,   // SPI FSM state, for an MMIO debug overlay
    output wire [15:0] dbg_io       // {1'b0, rd_err_token[3:0], rd_crc_err, retried, rd_token_timeout, last_io_R1}
);
   // ---------------------------------------------------------------------
   // 512-byte block buffer: 64 x 64-bit LE words, sync write / async read.
   // ---------------------------------------------------------------------
   reg [63:0] blockbuf [0:63];
   reg [ 5:0] eng_addr;
   reg [63:0] eng_wdata;
   reg        eng_we;
   wire [ 5:0] wr_addr = busy ? eng_addr  : buf_addr;
   wire [63:0] wr_data = busy ? eng_wdata : buf_wdata;
   wire        wr_en   = busy ? eng_we    : buf_we;
   always @(posedge clock) if (wr_en) blockbuf[wr_addr] <= wr_data;
   assign buf_rdata = blockbuf[buf_addr];

   // current data byte <-> block buffer (byte b -> word b/8, lane b%8, LE)
   reg  [8:0] byte_idx;          // 0..511 within the block
   wire [5:0] bb_word = byte_idx[8:3];
   wire [2:0] bb_lane = byte_idx[2:0];
   wire [7:0] wr_byte = blockbuf[bb_word][{bb_lane, 3'b000} +: 8];
   reg [63:0] cur_word;          // assembled on read

   // ---------------------------------------------------------------------
   // Byte-SPI engine (mode 0). Pulse bx_go with bx_tx; bx_done pulses with the
   // received bx_rx. One SCK byte = 8 bits, MSB first.
   // ---------------------------------------------------------------------
   reg        bx_go;
   reg [7:0]  bx_tx;
   reg        bx_done;
   reg [7:0]  bx_rx;
   reg        bx_active;
   reg [7:0]  bx_shift;
   reg [3:0]  bx_bits;           // rising edges remaining
   reg        bx_phase;          // 0: SCK low half, 1: SCK high half
   reg [15:0] bx_div;
   wire [15:0] half = ready ? (fast_half != 16'd0 ? fast_half : FAST_HALF) : SLOW_HALF;

   // MISO is asynchronous to clock (driven by the card); synchronize it before
   // sampling so the capture is robust regardless of P&R timing margin.
   reg [1:0]  miso_sync;
   always @(posedge clock) miso_sync <= reset ? 2'b11 : {miso_sync[0], miso};
   wire miso_s = miso_sync[1];

`ifndef SYNTHESIS
   // The 2-FF miso_sync (+ the registered SCK->model->miso loop in closed-loop sims)
   // costs 3-4 clocks, so the rising-edge sample only sees the CURRENT bit when the
   // half period covers it: half >= 3. Below that, any bit that just changed reads
   // stale -- 0xFF/0x00 survive, data/tokens corrupt. That was the sim-only vda
   // "sector 0 I/O error" (read token 0xFE misread -> TO_READ timeout -> IOERR).
   // Fail loudly instead of lying; HW (half=40) is unaffected.
   always @(posedge clock)
      if (!reset && bx_go && !bx_active && half < 16'd3)
         $fatal(1, "sd_spi_host: half=%0d < 3 violates the miso sampling margin", half);
`endif

   always @(posedge clock) begin
      bx_done <= 1'b0;
      if (reset) begin
         bx_active <= 1'b0; sck <= 1'b0; mosi <= 1'b1; bx_div <= 16'd0;
      end else if (bx_go && !bx_active) begin
         bx_active <= 1'b1; bx_shift <= bx_tx; mosi <= bx_tx[7];
         bx_bits <= 4'd8; bx_phase <= 1'b0; bx_div <= 16'd0; sck <= 1'b0;
      end else if (bx_active) begin
         if (bx_div >= half) begin
            bx_div <= 16'd0;
            if (!bx_phase) begin                 // rising edge: sample MISO
               sck <= 1'b1;
               bx_rx <= {bx_rx[6:0], miso_s};
               bx_bits <= bx_bits - 4'd1;
               bx_phase <= 1'b1;
            end else begin                        // falling edge: shift MOSI
               sck <= 1'b0;
               if (bx_bits == 4'd0) begin
                  bx_active <= 1'b0; bx_done <= 1'b1;
               end else begin
                  bx_shift <= {bx_shift[6:0], 1'b1};
                  mosi <= bx_shift[6];
                  bx_phase <= 1'b0;
               end
            end
         end else
            bx_div <= bx_div + 16'd1;
      end
   end

   // ---------------------------------------------------------------------
   // Byte-transfer "subroutine": states set bx_tx + bx_ret, jump to S_BX.
   // ---------------------------------------------------------------------
   localparam [6:0]
     S_BX        = 7'd0,  S_BXW      = 7'd1,
     S_RESET     = 7'd2,  S_PWRUP    = 7'd3,
     S_CMD_BUILD = 7'd4,  S_CMD_SEND = 7'd5,  S_CMD_POLL = 7'd6,
     S_CMD_EXTRA = 7'd7,  S_CMD_TAIL = 7'd8,  S_CMD_IDLE = 7'd9,
     S_I_CMD0    = 7'd10, S_I_CMD0D  = 7'd11,
     S_I_CMD8    = 7'd12, S_I_CMD8D  = 7'd13,
     S_I_CMD55   = 7'd14, S_I_CMD55D = 7'd15,
     S_I_ACMD41  = 7'd16, S_I_ACMD41D= 7'd17,
     S_I_CMD58   = 7'd18, S_I_CMD58D = 7'd19,
     S_I_CMD9    = 7'd20, S_I_CMD9D  = 7'd21,
     S_CSD_TOK   = 7'd22, S_CSD_READ = 7'd23, S_CSD_DONE = 7'd24,
     S_READY     = 7'd25,
     S_IO_CMD    = 7'd26, S_IO_CMDD  = 7'd27,
     S_RD_TOK    = 7'd28, S_RD_DATA  = 7'd29, S_RD_CRC   = 7'd30,
     S_WR_TOK    = 7'd31, S_WR_DATA  = 7'd32, S_WR_CRC   = 7'd33,
     S_WR_RESP   = 7'd34, S_WR_BUSY  = 7'd35,
     S_IO_TAIL   = 7'd36, S_IO_IDLE  = 7'd37,
     S_COMPLETE  = 7'd38, S_ERROR    = 7'd39,
     S_IO_BLK    = 7'd40, S_IO_BLK_END = 7'd41,
     S_BLK_DONE  = 7'd42, S_MB_WBUSY = 7'd43,
     S_MB_RDRAIN0= 7'd44, S_MB_RDRAIN = 7'd45,
     S_FLUSH     = 7'd46,
     S_STATUS    = 7'd47, S_STATUSD = 7'd48;

   reg [6:0]  state, bx_ret;
   reg [15:0] init_cnt;
   reg        v2_card;
   reg [31:0] ocr;
   reg [19:0] poll_cnt;   // byte-poll counter (command R1 poll, CRC byte counting)
   // Card media-timing waits (read access, write programming) are WALL-CLOCK, not
   // SCK-relative: count core clocks so the budget doesn't shrink as the transfer
   // clock rises. A byte-count timeout collapsed at high SCK (~125 ms at 12.8 MHz)
   // and wedged writes; these hold steady at any speed.
   reg [28:0] to_cnt;
   localparam [27:0] TO_READ  = 28'd100000000;  // ~300 ms  read data token
   localparam [27:0] TO_WRITE = 28'd200000000;  // ~600 ms  write busy
   // ~1 s for a card to initialise, as 405,000 cycles of the init clock: simulations run that one faster
   localparam [28:0] TO_INIT  = 29'd810000 * SLOW_HALF;

   // command engine scratch
   reg [5:0]  c_idx;
   reg [31:0] c_arg;
   reg [7:0]  c_crc;
   reg [2:0]  c_extra;           // extra response bytes after R1
   reg        c_keepcs;          // leave CS asserted (for data commands)
   reg [6:0]  c_ret;             // where to go when the command finishes
   reg [2:0]  c_step;            // byte index 0..6 while sending the frame
   reg [2:0]  c_ecnt;            // extra-byte counter
   reg [7:0]  resp [0:4];        // R1 + up to 4 extra bytes
   reg [7:0]  csd  [0:15];
   reg [3:0]  csd_idx;
   reg        op_write;
   reg [31:0] op_sector;
   reg        op_last;    // this block is the last (or only) of the run
   reg        cmd_open;   // a multi-block command is open (CS held, card streaming)
   reg        io_ok;

   wire [7:0] frame_byte = (c_step == 3'd0) ? {2'b01, c_idx} :
                           (c_step == 3'd1) ? c_arg[31:24] :
                           (c_step == 3'd2) ? c_arg[23:16] :
                           (c_step == 3'd3) ? c_arg[15:8]  :
                           (c_step == 3'd4) ? c_arg[7:0]   : c_crc;
   // The capacity in 512-byte sectors. CSD version 2.0: (C_SIZE + 1) * 1024. Version 1.0 (cards up to
   // 2 GB): (C_SIZE + 1) << (C_SIZE_MULT + 2) blocks of 1 << READ_BL_LEN bytes.
   wire [21:0] csd_c_size  = {csd[7][5:0], csd[8], csd[9]};
   wire [11:0] csd1_c_size = {csd[6][1:0], csd[7], csd[8][7:6]};
   wire [ 4:0] csd1_shift  = {2'd0, csd[9][1:0], csd[10][7]} + {1'b0, csd[5][3:0]} - 5'd7;
   wire [31:0] csd_sectors = csd[0][7:6] == 2'd0 ? ({20'd0, csd1_c_size} + 32'd1) << csd1_shift
                                                 : ({10'd0, csd_c_size} + 32'd1) << 10;

   reg [7:0] dbg_r1;       // R1 of the last block command
   reg       dbg_rd_to;    // sticky: a read-token poll timed out
   reg       dbg_retried;  // sticky: a read was retried after a failure
   reg       dbg_crc_err;  // sticky: a read block failed the data CRC16
   reg [3:0] dbg_rd_err;   // sticky: the last data error token's flags (0 = none)
   reg [2:0] io_retry;     // remaining read retries
   assign busy = (state != S_READY);
   assign dbg_state = state;
   assign dbg_io = {1'b0, dbg_rd_err, dbg_crc_err, dbg_retried, dbg_rd_to, dbg_r1};

   // CRC16-CCITT (x^16+x^12+x^5+1, init 0) over read data — the card always
   // transmits it after each block even with SPI CRC checking off.
   reg [15:0] rd_crc;
   function [15:0] crc16_byte(input [15:0] c, input [7:0] d);
      integer k;
      reg [15:0] x;
      begin
         x = c ^ {d, 8'd0};
         for (k = 0; k < 8; k = k + 1)
            x = {x[14:0], 1'b0} ^ (x[15] ? 16'h1021 : 16'h0000);
         crc16_byte = x;
      end
   endfunction

   integer i;
   always @(posedge clock) begin
      done   <= 1'b0;
      error  <= 1'b0;
      bx_go  <= 1'b0;
      eng_we <= 1'b0;
      if (to_cnt != 28'd0) to_cnt <= to_cnt - 28'd1;  // wall-clock countdown (re-armed on entry to a media wait)
      if (reset) begin
         state <= S_RESET; ready <= 1'b0; cs_n <= 1'b1;
         capacity_sectors <= 32'd0; v2_card <= 1'b0; to_cnt <= 28'd0;
         cmd_open <= 1'b0;
         // dbg_r1/dbg_rd_to/dbg_retried deliberately NOT reset here, so the last
         // read's failure mode survives a CPU reset and can be read from
         // the monitor at 0x10002F08 after a boot failure.
      end else case (state)
        // ---- byte-transfer subroutine ----
        S_BX:  begin bx_go <= 1'b1; state <= S_BXW; end
        S_BXW: if (bx_done) state <= bx_ret;

        // ---- power-up: FLUSH_BYTES of 0xFF with CS low, then INIT_BYTES idle bytes with CS high ----
        // A card left mid-transfer by a reconfiguration keeps its state: it ignores clocks while
        // CS is high and, once CS drops, takes CMD0's bytes as the rest of its data block, so it
        // never re-initialises and answers later reads with an error token (S_RD_TOK). The flush
        // drains a pending read block or completes a pending write block, after which the card
        // is back in its transfer state and CMD0 lands. A card at power-up sees only idle bytes
        // (no start bit) and is unaffected.
        S_RESET: begin
           cs_n <= 1'b0; init_cnt <= FLUSH_BYTES; ready <= 1'b0; state <= S_FLUSH;
        end
        S_FLUSH: begin
           if (init_cnt == 16'd0) begin cs_n <= 1'b1; init_cnt <= INIT_BYTES; state <= S_PWRUP; end
           else begin bx_tx <= 8'hff; bx_ret <= S_FLUSH; init_cnt <= init_cnt - 16'd1; state <= S_BX; end
        end
        S_PWRUP: begin
           if (init_cnt == 16'd0) begin
              // CMD0, arg 0, crc 0x95, no extra
              c_idx<=6'd0; c_arg<=32'd0; c_crc<=8'h95; c_extra<=3'd0;
              c_keepcs<=1'b0; c_ret<=S_I_CMD0D; state<=S_CMD_BUILD;
           end else begin
              bx_tx <= 8'hff; bx_ret <= S_PWRUP; init_cnt <= init_cnt - 16'd1;
              state <= S_BX;
           end
        end

        // ---- generic command: CS low, 0xff, 6 frame bytes, poll R1, extra ----
        S_CMD_BUILD: begin
           cs_n <= 1'b0; c_step <= 3'd0; poll_cnt <= 16'd16; c_ecnt <= 3'd0;
           bx_tx <= 8'hff; bx_ret <= S_CMD_SEND; state <= S_BX;   // leading dummy
        end
        S_CMD_SEND: begin
           bx_tx <= frame_byte; bx_ret <= (c_step == 3'd5) ? S_CMD_POLL : S_CMD_SEND;
           c_step <= c_step + 3'd1; state <= S_BX;
        end
        S_CMD_POLL: begin
           if (!bx_rx[7]) begin                 // R1 received (top bit clear)
              resp[0] <= bx_rx;
              if (c_extra == 3'd0) state <= c_keepcs ? c_ret : S_CMD_TAIL;
              else begin bx_tx<=8'hff; bx_ret<=S_CMD_EXTRA; state<=S_BX; end
           end else if (poll_cnt == 16'd0) begin
              resp[0] <= 8'hff; state <= c_keepcs ? c_ret : S_CMD_TAIL;  // no R1
           end else begin
              poll_cnt <= poll_cnt - 16'd1;
              bx_tx <= 8'hff; bx_ret <= S_CMD_POLL; state <= S_BX;
           end
        end
        S_CMD_EXTRA: begin
           resp[1 + c_ecnt] <= bx_rx; c_ecnt <= c_ecnt + 3'd1;
           if (c_ecnt + 3'd1 == c_extra) state <= c_keepcs ? c_ret : S_CMD_TAIL;
           else begin bx_tx<=8'hff; bx_ret<=S_CMD_EXTRA; state<=S_BX; end
        end
        S_CMD_TAIL: begin cs_n <= 1'b1; bx_tx<=8'hff; bx_ret<=c_ret; state<=S_BX; end

        // ---- init sequence ----
        S_I_CMD0D: begin
           // R1 should be 0x01 (idle). Proceed to CMD8 regardless if responsive.
           c_idx<=6'd8; c_arg<=32'h000001AA; c_crc<=8'h87; c_extra<=3'd4;
           c_keepcs<=1'b0; c_ret<=S_I_CMD8D; state<=S_CMD_BUILD;
        end
        S_I_CMD8D: begin
           v2_card <= !resp[0][2] && resp[3]==8'h01 && resp[4]==8'hAA;
           to_cnt <= TO_INIT;
           c_idx<=6'd55; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd0;
           c_keepcs<=1'b0; c_ret<=S_I_CMD55D; state<=S_CMD_BUILD;
        end
        S_I_CMD55D: begin
           c_idx<=6'd41; c_arg<=v2_card ? 32'h40000000 : 32'd0; c_crc<=8'h01;
           c_extra<=3'd0; c_keepcs<=1'b0; c_ret<=S_I_ACMD41D; state<=S_CMD_BUILD;
        end
        S_I_ACMD41D: begin
           if (resp[0] == 8'd0) begin            // ready
              c_idx<=6'd58; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd4;
              c_keepcs<=1'b0; c_ret<=S_I_CMD58D; state<=S_CMD_BUILD;
           end else if (to_cnt == 29'd0) state <= S_ERROR;
           else begin
              c_idx<=6'd55; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd0;
              c_keepcs<=1'b0; c_ret<=S_I_CMD55D; state<=S_CMD_BUILD;
           end
        end
        S_I_CMD58D: begin
           ocr <= {resp[1], resp[2], resp[3], resp[4]};
           // CMD9 SEND_CSD: data command, keep CS, then read the 16-byte CSD.
           c_idx<=6'd9; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd0;
           c_keepcs<=1'b1; c_ret<=S_I_CMD9D; state<=S_CMD_BUILD;
        end
        S_I_CMD9D: begin
           if (resp[0] != 8'd0) state <= S_ERROR;
           else begin poll_cnt<=16'd1000; bx_tx<=8'hff; bx_ret<=S_CSD_TOK; state<=S_BX; end
        end
        S_CSD_TOK: begin
           if (bx_rx == 8'hFE) begin csd_idx<=4'd0; bx_tx<=8'hff; bx_ret<=S_CSD_READ; state<=S_BX; end
           else if (poll_cnt==16'd0) state<=S_ERROR;
           else begin poll_cnt<=poll_cnt-16'd1; bx_tx<=8'hff; bx_ret<=S_CSD_TOK; state<=S_BX; end
        end
        S_CSD_READ: begin
           csd[csd_idx] <= bx_rx; csd_idx <= csd_idx + 4'd1;
           if (csd_idx == 4'd15) begin bx_tx<=8'hff; bx_ret<=S_CSD_DONE; state<=S_BX; end  // 1st CRC byte
           else begin bx_tx<=8'hff; bx_ret<=S_CSD_READ; state<=S_BX; end
        end
        S_CSD_DONE: begin
           // 2nd CRC byte, then deassert.
           capacity_sectors <= csd_sectors;
           cs_n <= 1'b1; bx_tx<=8'hff; bx_ret<=S_READY; state<=S_BX;
        end

        S_READY: begin
           ready <= 1'b1;
           if (req_valid) begin
              op_write <= req_write; op_sector <= req_sector; op_last <= req_last;
              io_ok <= 1'b1;
              io_retry <= 3'd7;        // up to 7 retries on a failed single-block read
              state <= S_IO_CMD;
           end
        end

        // ---- per-request: CMD17 (read) or CMD24 (write), CS kept low ----
        S_IO_CMD: begin
           if (cmd_open) begin
              // multi-block run already open: stream the next block, no command
              state <= S_IO_BLK;
           end else begin
              // CMD17/24 for a lone block; CMD18/25 opens a multi-block run
              c_idx <= op_write ? (op_last ? 6'd24 : 6'd25)
                                : (op_last ? 6'd17 : 6'd18);
              c_arg <= ocr[30] ? op_sector : (op_sector << 9);  // CCS: block vs byte addr
              c_crc<=8'h01; c_extra<=3'd0; c_keepcs<=1'b1;
              c_ret<=S_IO_CMDD; state<=S_CMD_BUILD;
              if (!op_last) cmd_open <= 1'b1;
           end
        end
        S_IO_CMDD: begin
           dbg_r1 <= resp[0];
           if (resp[0] != 8'd0) begin io_ok<=1'b0; cmd_open<=1'b0; state<=S_IO_TAIL; end
           else state <= S_IO_BLK;   // command accepted: transfer this block
        end

        // ---- start one block's data phase (lone block or a multi-block element) ----
        S_IO_BLK: begin
           if (op_write) begin
              // multi-block (CMD25) blocks use the 0xFC start token; lone CMD24 uses 0xFE
              byte_idx<=9'd0; bx_tx<= cmd_open ? 8'hFC : 8'hFE; bx_ret<=S_WR_DATA; state<=S_BX;
           end else begin
              to_cnt<=TO_READ; bx_tx<=8'hff; bx_ret<=S_RD_TOK; state<=S_BX;
           end
        end

        // ---- read: wait token 0xFE, read 512 bytes, check 2 CRC bytes ----
        S_RD_TOK: begin
           if (bx_rx == 8'hFE) begin byte_idx<=9'd0; cur_word<=64'd0; rd_crc<=16'd0; bx_tx<=8'hff; bx_ret<=S_RD_DATA; state<=S_BX; end
           // a data error token (0000xxxx, nonzero): the card refused the block -- out of range, a
           // card ECC failure, a CC error. Reported at once and kept in dbg_io, not waited out as "no token".
           else if (bx_rx[7:4] == 4'h0 && bx_rx[3:0] != 4'h0) begin io_ok<=1'b0; dbg_rd_err<=bx_rx[3:0]; state<=S_IO_BLK_END; end
           else if (to_cnt==28'd0) begin io_ok<=1'b0; dbg_rd_to<=1'b1; state<=S_IO_BLK_END; end
           else begin bx_tx<=8'hff; bx_ret<=S_RD_TOK; state<=S_BX; end
        end
        S_RD_DATA: begin
           cur_word[{bb_lane, 3'b000} +: 8] <= bx_rx;
           rd_crc <= crc16_byte(rd_crc, bx_rx);
           if (bb_lane == 3'd7) begin
              eng_we<=1'b1; eng_addr<=bb_word;
              eng_wdata <= {bx_rx, cur_word[55:0]};        // complete the word
           end
           if (byte_idx == 9'd511) begin bx_tx<=8'hff; bx_ret<=S_RD_CRC; poll_cnt<=16'd1; state<=S_BX; end
           else begin byte_idx<=byte_idx+9'd1; bx_tx<=8'hff; bx_ret<=S_RD_DATA; state<=S_BX; end
        end
        S_RD_CRC: begin
           // hi byte arrives with poll_cnt==1, lo with 0; a mismatch means a bit
           // flipped somewhere on the wire — fail the block so it gets retried
           // instead of letting the corruption pass as good data
           if (bx_rx != (poll_cnt==16'd1 ? rd_crc[15:8] : rd_crc[7:0])) begin
              io_ok <= 1'b0; dbg_crc_err <= 1'b1;
           end
           if (poll_cnt==16'd0) state<=S_IO_BLK_END;       // both CRC bytes consumed
           else begin poll_cnt<=poll_cnt-16'd1; bx_tx<=8'hff; bx_ret<=S_RD_CRC; state<=S_BX; end
        end

        // ---- write: 0xFE sent, send 512 bytes, 2 CRC, data-response, busy ----
        S_WR_DATA: begin
           bx_tx <= wr_byte; bx_ret <= (byte_idx==9'd511) ? S_WR_CRC : S_WR_DATA;
           if (byte_idx != 9'd511) byte_idx <= byte_idx + 9'd1;
           else poll_cnt <= 16'd2;   // 2 CRC bytes + 1 to capture data-response
           state <= S_BX;
        end
        S_WR_CRC: begin
           bx_tx<=8'hff; bx_ret <= (poll_cnt==16'd0) ? S_WR_RESP : S_WR_CRC;
           if (poll_cnt != 16'd0) poll_cnt <= poll_cnt - 16'd1;
           state<=S_BX;
        end
        S_WR_RESP: begin
           // data response token: xxx00101 = accepted
           if ((bx_rx & 8'h1f) != 8'h05) io_ok <= 1'b0;
           to_cnt<=TO_WRITE; bx_tx<=8'hff; bx_ret<=S_WR_BUSY; state<=S_BX;
        end
        S_WR_BUSY: begin                                    // card holds MISO low while writing
           if (bx_rx == 8'hff) state <= S_IO_BLK_END;       // busy released
           else if (to_cnt==28'd0) begin io_ok<=1'b0; state<=S_IO_BLK_END; end
           else begin bx_tx<=8'hff; bx_ret<=S_WR_BUSY; state<=S_BX; end
        end

        // ---- end of one block: lone block, multi-block continue, or terminate ----
        S_IO_BLK_END: begin
           if (!io_ok) begin
              // error: stop an open run so the card halts, else just close out
              if (cmd_open) begin
                 cmd_open <= 1'b0;
                 if (op_write) begin to_cnt<=TO_WRITE; bx_tx<=8'hFD; bx_ret<=S_MB_WBUSY; state<=S_BX; end
                 else begin c_idx<=6'd12; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd0;
                            c_keepcs<=1'b1; c_ret<=S_MB_RDRAIN0; state<=S_CMD_BUILD; end
              end else state <= S_IO_TAIL;
           end else if (!cmd_open) begin
              state <= S_IO_TAIL;            // lone block (CMD17/24) done
           end else if (!op_last) begin
              state <= S_BLK_DONE;           // more blocks in the run: keep it open
           end else begin
              // last block of a multi-block run: stop transmission
              cmd_open <= 1'b0;
              if (op_write) begin to_cnt<=TO_WRITE; bx_tx<=8'hFD; bx_ret<=S_MB_WBUSY; state<=S_BX; end
              else begin c_idx<=6'd12; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd0;
                         c_keepcs<=1'b1; c_ret<=S_MB_RDRAIN0; state<=S_CMD_BUILD; end
           end
        end
        // multi-block element complete; CS held, run open — pulse done, await next req
        S_BLK_DONE: begin done <= 1'b1; state <= S_READY; end
        // wait out programming after the 0xFD stop-tran token (write multi-block)
        S_MB_WBUSY: begin
           if (bx_rx == 8'hff) state <= S_IO_TAIL;
           else if (to_cnt==28'd0) begin io_ok<=1'b0; state<=S_IO_TAIL; end
           else begin bx_tx<=8'hff; bx_ret<=S_MB_WBUSY; state<=S_BX; end
        end
        // multi-block read stop: CMD12 was sent but a real card finishes the
        // in-flight block before its R1, so don't trust a mid-stream R1 — clock
        // past the remaining block (CS held) until the bus idles, then release.
        S_MB_RDRAIN0: begin poll_cnt<=20'd1024; bx_tx<=8'hff; bx_ret<=S_MB_RDRAIN; state<=S_BX; end
        S_MB_RDRAIN: begin
           if (poll_cnt==20'd0) state<=S_IO_TAIL;
           else begin poll_cnt<=poll_cnt-20'd1; bx_tx<=8'hff; bx_ret<=S_MB_RDRAIN; state<=S_BX; end
        end

        // ---- end of a request: CS high, then CMD13 (SEND_STATUS). The data response only says that the
        // card took a block; an error while programming it shows here, in either byte of the R2 response.
        // Reading the status clears it. A read asks too, so that what it leaves behind (a refused block,
        // "out of range" after a run up to the last sector) does not fail the next write. ----
        S_IO_TAIL: begin cs_n<=1'b1; bx_tx<=8'hff; bx_ret<=S_STATUS; state<=S_BX; end
        S_STATUS: begin
           c_idx<=6'd13; c_arg<=32'd0; c_crc<=8'h01; c_extra<=3'd1;
           c_keepcs<=1'b0; c_ret<=S_STATUSD; state<=S_CMD_BUILD;
        end
        S_STATUSD: begin
           if (op_write && (resp[0] != 8'd0 || resp[1] != 8'd0)) io_ok <= 1'b0;
           state <= S_IO_IDLE;
        end
        S_IO_IDLE: begin
           if (!io_ok && !op_write && io_retry != 3'd0) begin
              // re-read op_sector from scratch; a failed multi-block run was
              // CMD12-closed above, so this reopens CMD18 at the failed block
              // and the caller's run continues as if nothing happened
              io_retry <= io_retry - 3'd1; io_ok <= 1'b1;
              dbg_retried <= 1'b1; state <= S_IO_CMD;
           end else
              state <= io_ok ? S_COMPLETE : S_ERROR;
        end

        S_COMPLETE: begin done <= 1'b1; state <= S_READY; end
        S_ERROR:    begin error <= 1'b1; state <= ready ? S_READY : S_ERROR; end

        default: state <= S_ERROR;
      endcase
   end
endmodule

`default_nettype wire
