`timescale 1ns / 1ps
`default_nettype none

// virtio-blk backend backed by a native-mode SD card (via sd_host).
//
// Walks the standard 3-descriptor blk request chain (header / data / status),
// then moves the data segment one 512-byte sector at a time between the guest
// buffer (DDR, over the AXI master) and the SD card (via sd_host's 512-byte
// block buffer):
//
//   T_IN  (read):  for each sector  sd_host READ -> buffer, buffer -> guest DDR
//   T_OUT (write): for each sector  guest DDR -> buffer, buffer -> sd_host WRITE
//
// One AXI master only (DDR/guest side); the SD bus is owned entirely by the
// embedded sd_host. A faster storage host later replaces sd_host behind this
// same frontend.
//
// Assumptions (valid for Linux block I/O):
//   - the data descriptor is one segment (hdr/data/status chain, no extra NEXT)
//   - data buffers are 8-byte aligned and a whole number of 512-byte sectors.
module virtio_blk #(
    parameter [31:0] QUEUE_SIZE       = 32'd8,        /* virtqueue depth, power of two */
    parameter [15:0] SD_SLOW_HALF     = 16'd416,      /* sd_spi_host SCK dividers */
    parameter [15:0] SD_FAST_HALF     = 16'd12,       /*   (~400 kHz / ~12 MHz) */
    parameter [15:0] SD_INIT_TICKS    = 16'd10        /*   init idle bytes */
) (
    input  wire        clock,
    input  wire        reset,

    input  wire        queue_notify_pulse,
    input  wire [31:0] queue_notify_value,
    input  wire [31:0] queue_num,
    input  wire        queue_ready,
    input  wire [63:0] queue_desc,
    input  wire [63:0] queue_driver,
    input  wire [63:0] queue_device,
    input  wire [ 7:0] device_status,
    output reg         used_buffer_interrupt,
    output wire [31:0] capacity_sectors,    // from the card's CSD (for virtio config)

    // Runtime SD transfer-clock override (SCK half-period; 0 = compile default).
    input  wire [15:0] sd_fast_half,

    // Debug readout (parent muxes into an MMIO overlay).
    input  wire [ 1:0] debug_sel,
    output wire [31:0] debug_word,
    // Always-on hang-diagnosis bus for the device-side ILA (ui_clk):
    //   [21:16]=state  [15:9]=sd_spi_state  [8]=sd_busy [7]=sd_done [6]=sd_error [5]=sd_ready
    //   [4]=dma_rsp_error  [3:0]=sectors_left[3:0]
    output wire [21:0] dbg,

    // the DMA port: a command to dma_master (one at a time, a one-cycle cmd_valid while
    // cmd_ready, the fields held until the answer), its answer a one-cycle rsp_valid
    output reg         dma_cmd_valid,
    input  wire        dma_cmd_ready,
    output reg         dma_cmd_write,
    output reg         dma_cmd_stream,
    output reg  [31:0] dma_cmd_addr,
    output reg  [63:0] dma_cmd_wdata,
    output reg  [ 7:0] dma_cmd_wstrb,
    output wire        dma_cmd_reset,       // the device is in reset: its command there is void
    input  wire        dma_rsp_valid,
    input  wire [63:0] dma_rsp_rdata,
    input  wire        dma_rsp_error,

    // SD card pins (SPI mode).
    output wire        sd_sck,
    output wire        sd_mosi,
    input  wire        sd_miso,
    output wire        sd_cs_n
);
   localparam [5:0] S_IDLE             = 6'd0;
   localparam [5:0] S_READ_AVAIL       = 6'd1;
   localparam [5:0] S_WAIT_AVAIL       = 6'd2;
   localparam [5:0] S_READ_RING        = 6'd3;
   localparam [5:0] S_WAIT_RING        = 6'd4;
   localparam [5:0] S_READ_DESC0_ADDR  = 6'd5;
   localparam [5:0] S_WAIT_DESC0_ADDR  = 6'd6;
   localparam [5:0] S_READ_DESC0_INFO  = 6'd7;
   localparam [5:0] S_WAIT_DESC0_INFO  = 6'd8;
   localparam [5:0] S_READ_DESC1_ADDR  = 6'd9;
   localparam [5:0] S_WAIT_DESC1_ADDR  = 6'd10;
   localparam [5:0] S_READ_DESC1_INFO  = 6'd11;
   localparam [5:0] S_WAIT_DESC1_INFO  = 6'd12;
   localparam [5:0] S_READ_DESC2_ADDR  = 6'd13;
   localparam [5:0] S_WAIT_DESC2_ADDR  = 6'd14;
   localparam [5:0] S_READ_DESC2_INFO  = 6'd15;
   localparam [5:0] S_WAIT_DESC2_INFO  = 6'd16;
   localparam [5:0] S_READ_HDR0        = 6'd17;
   localparam [5:0] S_WAIT_HDR0        = 6'd18;
   localparam [5:0] S_READ_HDR1        = 6'd19;
   localparam [5:0] S_WAIT_HDR1        = 6'd20;
   localparam [5:0] S_RD_SECTOR        = 6'd21;   // command SD read of a sector
   localparam [5:0] S_RD_WAIT          = 6'd22;
   localparam [5:0] S_RD_WORD          = 6'd23;   // buffer -> guest DDR
   localparam [5:0] S_RD_WORD_W        = 6'd24;
   localparam [5:0] S_WR_SECTOR        = 6'd25;   // gather a sector into buffer
   localparam [5:0] S_WR_WORD          = 6'd26;   // guest DDR -> buffer
   localparam [5:0] S_WR_WORD_W        = 6'd27;
   localparam [5:0] S_WR_STORE         = 6'd28;
   localparam [5:0] S_WR_CMD           = 6'd29;   // command SD write of a sector
   localparam [5:0] S_WR_WAIT          = 6'd30;
   localparam [5:0] S_WRITE_STATUS     = 6'd31;
   localparam [5:0] S_WAIT_STATUS      = 6'd32;
   localparam [5:0] S_WRITE_USED_ID    = 6'd33;
   localparam [5:0] S_WAIT_USED_ID     = 6'd34;
   localparam [5:0] S_WRITE_USED_LEN   = 6'd35;
   localparam [5:0] S_WAIT_USED_LEN    = 6'd36;
   localparam [5:0] S_WRITE_USED_IDX   = 6'd37;
   localparam [5:0] S_WAIT_USED_IDX    = 6'd38;
   localparam [5:0] S_COMPLETE         = 6'd39;

   localparam [15:0] VRING_DESC_F_NEXT  = 16'h0001;
   localparam [15:0] VRING_DESC_F_WRITE = 16'h0002;
   localparam [31:0] VIRTIO_BLK_T_IN    = 32'd0;
   localparam [31:0] VIRTIO_BLK_T_OUT   = 32'd1;
   localparam [ 7:0] VIRTIO_BLK_S_OK    = 8'd0;
   localparam [ 7:0] VIRTIO_BLK_S_IOERR = 8'd1;
   localparam [ 7:0] VIRTIO_BLK_S_UNSUPP = 8'd2;

   wire [15:0] ring_mask  = QUEUE_SIZE[15:0] - 16'd1;

   reg [5:0]  state;
   reg [15:0] last_avail_idx;
   reg [15:0] avail_idx;       /* last published avail.idx (for draining a batch) */
   reg        notify_pending;  /* a notify seen while busy; re-poll on completion */
   reg        notify_ever, left_idle_ever, returned_idle_ever;  // ILA_DEV sticky diagnostics
   reg [15:0] used_idx;
   reg [15:0] head_desc;
   reg [15:0] desc1_index;
   reg [15:0] desc2_index;
   reg [63:0] desc0_addr;
   reg [31:0] desc0_len;
   reg [15:0] desc0_flags;
   reg [63:0] desc1_addr;
   reg [31:0] desc1_len;
   reg [15:0] desc1_flags;
   reg [63:0] desc2_addr;
   reg [31:0] desc2_len;
   reg [15:0] desc2_flags;
   reg [31:0] req_type;
   reg [63:0] req_sector;
   reg [ 7:0] status_byte;
   reg [31:0] used_len;

   // Data-transfer bookkeeping.
   reg [31:0] blk_sector;     // current SD sector
   reg [22:0] sectors_left;   // sectors remaining in this request
   reg [ 5:0] word_in_blk;    // 0..63 word within the current 512-byte sector
   reg [28:0] glob_word;      // word offset within the guest data buffer
   reg [63:0] wbuf_data;      // guest word staged for the block buffer

   wire [15:0] avail_slot = last_avail_idx & ring_mask;
   wire [15:0] used_slot  = used_idx & ring_mask;
   wire [15:0] next_avail_idx = last_avail_idx + 16'd1;
   wire        blk_notify = queue_notify_pulse && queue_notify_value == 32'd0;

   wire [63:0] guest_word_addr = desc1_addr + {32'd0, glob_word, 3'd0};

   // Request stays within the card (sector*512 + len <= capacity).
   wire [31:0] sd_capacity;
   assign capacity_sectors = sd_capacity;
   wire [63:0] req_byte_end = (req_sector << 9) + {32'd0, desc1_len};
   wire        bounds_ok    = req_sector[63:32] == 32'd0 &&
                              req_byte_end <= {23'd0, sd_capacity, 9'd0};

   // sd_host block interface.
   reg         sd_req_valid;
   reg         sd_req_write;
   reg  [31:0] sd_req_sector;
   reg         sd_req_last;     // last block of a contiguous run (drives CMD18/25 multi-block)
   wire        sd_busy, sd_done, sd_error, sd_ready;
   wire [63:0] sd_buf_rdata;
   wire        sd_buf_we = (state == S_WR_STORE);
   wire [6:0]  sd_spi_state;
   wire [15:0] sd_spi_io;

   // Debug overlay: 0=capacity, 1=state {blk_state, spi_state, ready}, 2=io {rd_to, R1}.
   wire [31:0] dbg_state_word = {16'd0, 1'b0, sd_ready, state, 1'b0, sd_spi_state};
   assign debug_word = (debug_sel == 2'd0) ? sd_capacity     :
                       (debug_sel == 2'd1) ? dbg_state_word  :
                                             {16'd0, sd_spi_io};
   // ILA_DEV overlay (22b): WHY the backend won't service the mount read. The 3 STICKY bits answer
   // the fork with a static trigger_now capture: notify_ever=0 -> the queue-notify never reached the
   // device (MMIO path broken; explains why the fence had no effect); notify_ever=1 & left_idle_ever=0
   // -> notify came but the S_IDLE gate blocked (see driver_ok/queue_configured/sd_ready); returned_
   // idle_ever=1 -> backend started but read a STALE avail_idx and bounced (the DDR ring-write race).
   // driver_ok/queue_configured are forward net refs (declared below), legal for a continuous assign.
   // [21]dma_err [20]returned_idle_ev [19]left_idle_ev [18]notify_ev [17:14]avail[3:0]
   // [13:10]last_avail[3:0] [9]sd_ready [8]notify [7]queue_cfg [6]driver_ok [5:0]state
   assign dbg = {dma_rsp_error, returned_idle_ever, left_idle_ever, notify_ever,
                 avail_idx[3:0], last_avail_idx[3:0], sd_ready,
                 blk_notify | notify_pending, queue_configured, driver_ok, state};

   function [15:0] get16;
      input [63:0] word;
      input [2:0] byte_offset;
      /* verilator lint_off UNUSEDSIGNAL */
      reg [63:0] shifted;
      /* verilator lint_on UNUSEDSIGNAL */
      begin
         shifted = word >> ({3'd0, byte_offset} * 6'd8);
         get16 = shifted[15:0];
      end
   endfunction

   function [31:0] get32;
      input [63:0] word;
      input [2:0] byte_offset;
      /* verilator lint_off UNUSEDSIGNAL */
      reg [63:0] shifted;
      /* verilator lint_on UNUSEDSIGNAL */
      begin
         shifted = word >> ({3'd0, byte_offset} * 6'd8);
         get32 = shifted[31:0];
      end
   endfunction

   function [7:0] write_strobe;
      input [2:0] byte_offset;
      input [3:0] byte_count;
      begin
         write_strobe = ((8'h01 << byte_count) - 8'h01) << byte_offset;
      end
   endfunction

   function [63:0] write_shift;
      input [63:0] data;
      input [2:0] byte_offset;
      begin
         write_shift = data << ({3'd0, byte_offset} * 6'd8);
      end
   endfunction

`include "dram_window.vh"
   wire driver_ok = device_status[2];
   assign dma_cmd_reset = device_status == 8'd0;
   wire queue_configured = queue_ready && queue_num != 32'd0 &&
                           dram_ok(queue_desc) && dram_ok(queue_driver) && dram_ok(queue_device);

   // stream: a sector's words in guest memory (dma_master); 0 for the rings, descriptors and status
   task start_read64;
      input        stream;
      input [63:0] addr;
      begin
         dma_cmd_valid <= 1'b1;
         dma_cmd_write <= 1'b0;
         dma_cmd_stream <= stream;
         if (!dram_ok(addr)) $fatal(1, "virtio_blk: DMA address %h is outside DRAM", addr);
         dma_cmd_addr <= dram_axi(addr);
         dma_cmd_wdata <= 64'd0;
         dma_cmd_wstrb <= 8'd0;
      end
   endtask

   task start_write;
      input        stream;
      input [63:0] addr;
      input [63:0] data;
      input [7:0]  strobe;
      begin
         dma_cmd_valid <= 1'b1;
         dma_cmd_write <= 1'b1;
         dma_cmd_stream <= stream;
         if (!dram_ok(addr)) $fatal(1, "virtio_blk: DMA address %h is outside DRAM", addr);
         dma_cmd_addr <= dram_axi(addr);
         dma_cmd_wdata <= data;
         dma_cmd_wstrb <= strobe;
      end
   endtask

   always @(posedge clock) begin
      dma_cmd_valid <= 1'b0;
      used_buffer_interrupt <= 1'b0;

      if (reset || device_status == 8'd0) begin
         state <= S_IDLE;
         last_avail_idx <= 16'd0;
         avail_idx <= 16'd0;
         notify_pending <= 1'b0;
         notify_ever <= 1'b0; left_idle_ever <= 1'b0; returned_idle_ever <= 1'b0;  // ILA_DEV sticky
         used_idx <= 16'd0;
         head_desc <= 16'd0;
         desc1_index <= 16'd0;
         desc2_index <= 16'd0;
         desc0_addr <= 64'd0;
         desc0_len <= 32'd0;
         desc0_flags <= 16'd0;
         desc1_addr <= 64'd0;
         desc1_len <= 32'd0;
         desc1_flags <= 16'd0;
         desc2_addr <= 64'd0;
         desc2_len <= 32'd0;
         desc2_flags <= 16'd0;
         req_type <= 32'd0;
         req_sector <= 64'd0;
         status_byte <= VIRTIO_BLK_S_IOERR;
         used_len <= 32'd0;
         blk_sector <= 32'd0;
         sectors_left <= 23'd0;
         word_in_blk <= 6'd0;
         glob_word <= 29'd0;
         wbuf_data <= 64'd0;
         sd_req_valid <= 1'b0;
         sd_req_write <= 1'b0;
         sd_req_sector <= 32'd0;
         sd_req_last <= 1'b1;
      end else begin
         if (blk_notify) begin
            notify_pending <= 1'b1;
            notify_ever    <= 1'b1;   // ILA_DEV: a queue-notify EVER reached the device
         end

         case (state)
           S_IDLE: begin
              // Hold off while the card initialises (capacity not yet valid) — a
              // notify arriving earlier stays latched in notify_pending. An init that
              // failed (no card: sd_error held with sd_ready low) ends the wait too:
              // the capacity stays 0, so every request with data is out of range and
              // answered IOERR -- the serial number udev reads at boot (GET_ID)
              // included: no request waits on a card that is not there.
              // Hold off also while the SD host ends a block of a request that a device reset
              // cut off: until then it owns the block buffer, and a write's data would be lost.
              if (queue_configured && driver_ok && (sd_ready && !sd_busy || sd_error) &&
                  (blk_notify || notify_pending)) begin
                 notify_pending <= 1'b0;
                 left_idle_ever <= 1'b1;   // ILA_DEV: backend EVER started servicing a notify
                 state <= S_READ_AVAIL;
              end
           end

           S_READ_AVAIL: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_driver);
                 state <= S_WAIT_AVAIL;
              end
           end
           S_WAIT_AVAIL: begin
              if (dma_rsp_valid) begin
                 avail_idx <= get16(dma_rsp_rdata, (queue_driver[2:0] + 3'd2) & 3'h7);
                 if (dma_rsp_error ||
                     get16(dma_rsp_rdata, (queue_driver[2:0] + 3'd2) & 3'h7) == last_avail_idx) begin
                    returned_idle_ever <= 1'b1;   // ILA_DEV: bounced back to IDLE on a STALE avail_idx
                    state <= S_IDLE;
                 end else
                    state <= S_READ_RING;
              end
           end

           S_READ_RING: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_driver + 64'd4 + {47'd0, avail_slot, 1'b0});
                 state <= S_WAIT_RING;
              end
           end
           S_WAIT_RING: begin
              if (dma_rsp_valid) begin
                 head_desc <= get16(dma_rsp_rdata,
                                    (queue_driver[2:0] + 3'd4 +
                                     {last_avail_idx[1:0], 1'b0}) & 3'h7);
                 if (dma_rsp_error)
                    state <= S_IDLE;
                 else
                    state <= S_READ_DESC0_ADDR;
              end
           end

           S_READ_DESC0_ADDR: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, head_desc, 4'd0});
                 state <= S_WAIT_DESC0_ADDR;
              end
           end
           S_WAIT_DESC0_ADDR: begin
              if (dma_rsp_valid) begin
                 desc0_addr <= dma_rsp_rdata;
                 state <= dma_rsp_error ? S_IDLE : S_READ_DESC0_INFO;
              end
           end
           S_READ_DESC0_INFO: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, head_desc, 4'd8});
                 state <= S_WAIT_DESC0_INFO;
              end
           end
           S_WAIT_DESC0_INFO: begin
              if (dma_rsp_valid) begin
                 desc0_len <= dma_rsp_rdata[31:0];
                 desc0_flags <= dma_rsp_rdata[47:32];
                 desc1_index <= dma_rsp_rdata[63:48];
                 if (dma_rsp_error)
                    state <= S_IDLE;
                 else if ((dma_rsp_rdata[47:32] & VRING_DESC_F_NEXT) == 16'd0) begin
                    // Malformed chain (a blk request is always 3 descriptors): COMPLETE it
                    // with an empty used entry so the driver learns, instead of silently
                    // dropping it -- a silent drop here turned a corrupted descriptor into
                    // a permanent boot hang. The status byte cannot be written (its
                    // descriptor was never reached).  $display is sim-only.
                    $display("[virtio_blk] malformed chain at head desc %0d (no NEXT): completing empty", head_desc);
                    used_len <= 32'd0;
                    state <= S_WRITE_USED_ID;
                 end else
                    state <= S_READ_DESC1_ADDR;
              end
           end

           S_READ_DESC1_ADDR: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, desc1_index, 4'd0});
                 state <= S_WAIT_DESC1_ADDR;
              end
           end
           S_WAIT_DESC1_ADDR: begin
              if (dma_rsp_valid) begin
                 desc1_addr <= dma_rsp_rdata;
                 state <= dma_rsp_error ? S_IDLE : S_READ_DESC1_INFO;
              end
           end
           S_READ_DESC1_INFO: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, desc1_index, 4'd8});
                 state <= S_WAIT_DESC1_INFO;
              end
           end
           S_WAIT_DESC1_INFO: begin
              if (dma_rsp_valid) begin
                 desc1_len <= dma_rsp_rdata[31:0];
                 desc1_flags <= dma_rsp_rdata[47:32];
                 desc2_index <= dma_rsp_rdata[63:48];
                 if (dma_rsp_error)
                    state <= S_IDLE;
                 else if ((dma_rsp_rdata[47:32] & VRING_DESC_F_NEXT) == 16'd0) begin
                    // Malformed chain: complete-with-error, same as the desc0 case above.
                    $display("[virtio_blk] malformed chain at desc %0d (no NEXT): completing empty", desc1_index);
                    used_len <= 32'd0;
                    state <= S_WRITE_USED_ID;
                 end else
                    state <= S_READ_DESC2_ADDR;
              end
           end

           S_READ_DESC2_ADDR: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, desc2_index, 4'd0});
                 state <= S_WAIT_DESC2_ADDR;
              end
           end
           S_WAIT_DESC2_ADDR: begin
              if (dma_rsp_valid) begin
                 desc2_addr <= dma_rsp_rdata;
                 state <= dma_rsp_error ? S_IDLE : S_READ_DESC2_INFO;
              end
           end
           S_READ_DESC2_INFO: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, queue_desc + {44'd0, desc2_index, 4'd8});
                 state <= S_WAIT_DESC2_INFO;
              end
           end
           S_WAIT_DESC2_INFO: begin
              if (dma_rsp_valid) begin
                 desc2_len <= dma_rsp_rdata[31:0];
                 desc2_flags <= dma_rsp_rdata[47:32];
                 if (dma_rsp_error)
                    state <= S_IDLE;
                 else
                    state <= S_READ_HDR0;
              end
           end

           S_READ_HDR0: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, desc0_addr);
                 state <= S_WAIT_HDR0;
              end
           end
           S_WAIT_HDR0: begin
              if (dma_rsp_valid) begin
                 req_type <= get32(dma_rsp_rdata, desc0_addr[2:0]);
                 state <= dma_rsp_error ? S_IDLE : S_READ_HDR1;
              end
           end
           S_READ_HDR1: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b0, desc0_addr + 64'd8);
                 state <= S_WAIT_HDR1;
              end
           end
           S_WAIT_HDR1: begin
              if (dma_rsp_valid) begin
                 req_sector <= dma_rsp_rdata >> ({3'd0, desc0_addr[2:0]} * 6'd8);
                 blk_sector <= dma_rsp_rdata[31:0] >> ({3'd0, desc0_addr[2:0]} * 6'd8);
                 sectors_left <= desc1_len[31:9];
                 word_in_blk <= 6'd0;
                 glob_word <= 29'd0;
                 status_byte <= VIRTIO_BLK_S_OK;
                 used_len <= 32'd1;
                 if (dma_rsp_error) begin
                    state <= S_IDLE;
                 end else if (!bounds_ok) begin
                    status_byte <= VIRTIO_BLK_S_IOERR;
                    state <= S_WRITE_STATUS;
                 end else if (req_type == VIRTIO_BLK_T_IN &&
                              (desc1_flags & VRING_DESC_F_WRITE) != 16'd0 &&
                              (desc2_flags & VRING_DESC_F_WRITE) != 16'd0 &&
                              desc2_len != 32'd0) begin
                    used_len <= desc1_len + 32'd1;
                    state <= desc1_len == 32'd0 ? S_WRITE_STATUS : S_RD_SECTOR;
                 end else if (req_type == VIRTIO_BLK_T_OUT &&
                              (desc1_flags & VRING_DESC_F_WRITE) == 16'd0 &&
                              (desc2_flags & VRING_DESC_F_WRITE) != 16'd0 &&
                              desc2_len != 32'd0) begin
                    state <= desc1_len == 32'd0 ? S_WRITE_STATUS : S_WR_SECTOR;
                 end else begin
                    status_byte <= VIRTIO_BLK_S_UNSUPP;
                    state <= S_WRITE_STATUS;
                 end
              end
           end

           // ---- READ: SD block -> block buffer -> guest DDR ----
           S_RD_SECTOR: begin
              sd_req_write  <= 1'b0;
              sd_req_sector <= blk_sector;
              sd_req_last   <= (sectors_left == 23'd1);
              if (sd_busy && sd_req_valid) begin   // request accepted
                 sd_req_valid <= 1'b0;
                 word_in_blk  <= 6'd0;
                 state <= S_RD_WAIT;
              end else if (sd_ready && !sd_busy)    // host idle: issue
                 sd_req_valid <= 1'b1;
           end
           S_RD_WAIT: begin
              if (sd_error) begin
                 status_byte <= VIRTIO_BLK_S_IOERR;
                 state <= S_WRITE_STATUS;
              end else if (sd_done)
                 state <= S_RD_WORD;
           end
           S_RD_WORD: begin
              if (dma_cmd_ready) begin
                 start_write(1'b1, guest_word_addr, sd_buf_rdata, 8'hff);
                 state <= S_RD_WORD_W;
              end
           end
           S_RD_WORD_W: begin
              if (dma_rsp_valid) begin
                 if (dma_rsp_error) begin
                    status_byte <= VIRTIO_BLK_S_IOERR;
                    state <= S_WRITE_STATUS;
                 end else begin
                    glob_word <= glob_word + 29'd1;
                    if (word_in_blk == 6'd63) begin
                       blk_sector <= blk_sector + 32'd1;
                       if (sectors_left == 23'd1)
                          state <= S_WRITE_STATUS;
                       else begin
                          sectors_left <= sectors_left - 23'd1;
                          state <= S_RD_SECTOR;
                       end
                    end else begin
                       word_in_blk <= word_in_blk + 6'd1;
                       state <= S_RD_WORD;
                    end
                 end
              end
           end

           // ---- WRITE: guest DDR -> block buffer -> SD block ----
           S_WR_SECTOR: begin
              word_in_blk <= 6'd0;
              state <= S_WR_WORD;
           end
           S_WR_WORD: begin
              if (dma_cmd_ready) begin
                 start_read64(1'b1, guest_word_addr);
                 state <= S_WR_WORD_W;
              end
           end
           S_WR_WORD_W: begin
              if (dma_rsp_valid) begin
                 if (dma_rsp_error) begin
                    status_byte <= VIRTIO_BLK_S_IOERR;
                    state <= S_WRITE_STATUS;
                 end else begin
                    wbuf_data <= dma_rsp_rdata;
                    state <= S_WR_STORE;       // sd_buf_we asserted here
                 end
              end
           end
           S_WR_STORE: begin
              glob_word <= glob_word + 29'd1;
              if (word_in_blk == 6'd63)
                 state <= S_WR_CMD;
              else begin
                 word_in_blk <= word_in_blk + 6'd1;
                 state <= S_WR_WORD;
              end
           end
           S_WR_CMD: begin
              sd_req_write  <= 1'b1;
              sd_req_sector <= blk_sector;
              sd_req_last   <= 1'b1;  // writes stay single-block (CMD24); multi-block
                                      // write (CMD25) has an unresolved HW bug. Reads
                                      // use multi-block (CMD18) — that's the readahead win.
              if (sd_busy && sd_req_valid) begin   // request accepted
                 sd_req_valid <= 1'b0;
                 state <= S_WR_WAIT;
              end else if (sd_ready && !sd_busy)    // host idle: issue
                 sd_req_valid <= 1'b1;
           end
           S_WR_WAIT: begin
              if (sd_error) begin
                 status_byte <= VIRTIO_BLK_S_IOERR;
                 state <= S_WRITE_STATUS;
              end else if (sd_done) begin
                 blk_sector <= blk_sector + 32'd1;
                 if (sectors_left == 23'd1)
                    state <= S_WRITE_STATUS;
                 else begin
                    sectors_left <= sectors_left - 23'd1;
                    state <= S_WR_SECTOR;
                 end
              end
           end

           S_WRITE_STATUS: begin
              if (dma_cmd_ready) begin
                 start_write(1'b0, desc2_addr,
                             write_shift({56'd0, status_byte}, desc2_addr[2:0]),
                             write_strobe(desc2_addr[2:0], 4'd1));
                 state <= S_WAIT_STATUS;
              end
           end
           S_WAIT_STATUS: begin
              if (dma_rsp_valid)
                 state <= S_WRITE_USED_ID;
           end

           S_WRITE_USED_ID: begin
              if (dma_cmd_ready) begin
                 start_write(1'b0, queue_device + 64'd4 + {45'd0, used_slot, 3'd0},
                             write_shift({48'd0, head_desc}, (queue_device[2:0] + 3'd4) & 3'h7),
                             write_strobe((queue_device[2:0] + 3'd4) & 3'h7, 4'd4));
                 state <= S_WAIT_USED_ID;
              end
           end
           S_WAIT_USED_ID: begin
              if (dma_rsp_valid)
                 state <= S_WRITE_USED_LEN;
           end
           S_WRITE_USED_LEN: begin
              if (dma_cmd_ready) begin
                 start_write(1'b0, queue_device + 64'd8 + {45'd0, used_slot, 3'd0},
                             write_shift({32'd0, used_len}, queue_device[2:0]),
                             write_strobe(queue_device[2:0], 4'd4));
                 state <= S_WAIT_USED_LEN;
              end
           end
           S_WAIT_USED_LEN: begin
              if (dma_rsp_valid)
                 state <= S_WRITE_USED_IDX;
           end
           S_WRITE_USED_IDX: begin
              if (dma_cmd_ready) begin
                 start_write(1'b0, queue_device,
                             write_shift({32'd0, used_idx + 16'd1, 16'd0}, queue_device[2:0]),
                             write_strobe(queue_device[2:0], 4'd4));
                 state <= S_WAIT_USED_IDX;
              end
           end
           S_WAIT_USED_IDX: begin
              if (dma_rsp_valid)
                 state <= S_COMPLETE;
           end

           S_COMPLETE: begin
              used_idx <= used_idx + 16'd1;
              last_avail_idx <= next_avail_idx;
              used_buffer_interrupt <= 1'b1;
              // Drain the rest of this batch, then a notify that arrived while
              // busy, before going idle — so no notify is ever missed.
              if (next_avail_idx != avail_idx)
                 state <= S_READ_RING;
              else if (notify_pending) begin
                 notify_pending <= 1'b0;
                 state <= S_READ_AVAIL;
              end else
                 state <= S_IDLE;
           end

           default: state <= S_IDLE;
         endcase
      end
   end


   sd_spi_host #(
      .SLOW_HALF  (SD_SLOW_HALF),
      .FAST_HALF  (SD_FAST_HALF),
      .INIT_BYTES (SD_INIT_TICKS)
   ) sd (
      .clock      (clock),
      .reset      (reset),
      .fast_half  (sd_fast_half),
      .req_valid  (sd_req_valid),
      .req_write  (sd_req_write),
      .req_sector (sd_req_sector),
      .req_last   (sd_req_last),
      .busy       (sd_busy),
      .done       (sd_done),
      .error      (sd_error),
      .ready      (sd_ready),
      .capacity_sectors (sd_capacity),
      .buf_addr   (word_in_blk),
      .buf_wdata  (wbuf_data),
      .buf_we     (sd_buf_we),
      .buf_rdata  (sd_buf_rdata),
      .sck        (sd_sck),
      .mosi       (sd_mosi),
      .miso       (sd_miso),
      .cs_n       (sd_cs_n),
      .dbg_state  (sd_spi_state),
      .dbg_io     (sd_spi_io)
   );

   wire unused_inputs = &{1'b0, desc0_len, desc0_flags};
endmodule

`default_nettype wire
