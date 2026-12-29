`timescale 1ns / 1ps

// ============================================================================
// I2C Master Controller (Artix-7 FPGA Ready)
// - Supports 7-bit addressing, single-byte Write and Read, and Clock Stretching
// - Uses open-drain (tri-state) outputs for SCL and SDA
// - Uses 4-phase (quarter-clock) timing for clean setup/hold margins
// ============================================================================
module i2c_master #(
    parameter integer CLK_FREQ = 50_000_000, // Artix-7 system clock (100 MHz)
    parameter integer I2C_FREQ = 100_000      // I2C SCL frequency (100 kHz)
)(
    input  wire       clk,
    input  wire       rst,        // Active-high synchronous reset
    input  wire       start,      // Pulse HIGH for >=1 clk to start transfer
    input  wire       rw,         // 0 = Write, 1 = Read
    input  wire [6:0] slave_addr, // 7-bit I2C slave address
    input  wire [7:0] data_wr,    // Byte to write (when rw == 0)
    output reg  [7:0] data_rd,    // Byte read back (when rw == 1)
    output reg        busy,       // 1 = transfer in progress, 0 = idle
    output reg        done,       // 1-clk pulse when transfer completes
    output reg        ack_error,  // 1 = slave did not ACK (NACK received)
    inout  wire       scl,        // External I2C clock pin (open-drain)
    inout  wire       sda         // External I2C data pin  (open-drain)
);

    // 4 quarter-ticks per SCL cycle
    localparam integer DIVIDER = CLK_FREQ / (I2C_FREQ * 4);

    // FSM states
    localparam [3:0]
        ST_IDLE      = 4'd0,
        ST_START     = 4'd1,
        ST_ADDR      = 4'd2,
        ST_ACK_ADDR  = 4'd3,
        ST_WRITE     = 4'd4,
        ST_ACK_WRITE = 4'd5,
        ST_READ      = 4'd6,
        ST_NACK_READ = 4'd7,
        ST_STOP      = 4'd8;

    reg [3:0]  state;
    reg [1:0]  phase;       // 0..3 quarter-clock phase inside each bit
    reg [2:0]  bit_cnt;     // 7 down to 0
    reg [7:0]  addr_rw_reg; // {slave_addr, rw}
    reg [7:0]  wr_data_reg;
    reg [7:0]  rd_shift;

    // ------------------------------------------------------------------------
    // 1. Open-Drain Pin Drivers (Vivado infers IOBUF primitives)
    //    drive_low = 1 -> pull pin to 0V
    //    drive_low = 0 -> release pin (High-Z, external pull-up pulls to 3.3V)
    // ------------------------------------------------------------------------
    reg scl_drive_low;
    reg sda_drive_low;

    assign scl = scl_drive_low ? 1'b0 : 1'bz;
    assign sda = sda_drive_low ? 1'b0 : 1'bz;

    // ------------------------------------------------------------------------
    // 2. Two-Flip-Flop Input Synchronizers (prevents metastability on FPGA)
    // ------------------------------------------------------------------------
    reg [1:0] scl_sync_ff;
    reg [1:0] sda_sync_ff;

    always @(posedge clk) begin
        if (rst) begin
            scl_sync_ff <= 2'b11;
            sda_sync_ff <= 2'b11;
        end else begin
            scl_sync_ff <= {scl_sync_ff[0], scl};
            sda_sync_ff <= {sda_sync_ff[0], sda};
        end
    end

    wire scl_in = scl_sync_ff[1];
    wire sda_in = sda_sync_ff[1];

    // ------------------------------------------------------------------------
    // 3. Quarter-Clock Divider (pauses if slave holds SCL LOW = Clock Stretch)
    // ------------------------------------------------------------------------
    reg [15:0] div_cnt;
    wire clock_stretch = (state != ST_IDLE) && (state != ST_START) &&
                         (scl_drive_low == 1'b0) && (phase == 2'd2) && (scl_in == 1'b0);

    wire q_tick = (div_cnt == DIVIDER - 1) && !clock_stretch;

    always @(posedge clk) begin
        if (rst || state == ST_IDLE) begin
            div_cnt <= 16'd0;
        end else if (clock_stretch) begin
            div_cnt <= div_cnt; // Wait until slave releases SCL
        end else if (div_cnt == DIVIDER - 1) begin
            div_cnt <= 16'd0;
        end else begin
            div_cnt <= div_cnt + 16'd1;
        end
    end

    // ------------------------------------------------------------------------
    // 4. Main I2C State Machine
    // ------------------------------------------------------------------------
    always @(posedge clk) begin
        if (rst) begin
            state         <= ST_IDLE;
            phase         <= 2'd0;
            bit_cnt       <= 3'd7;
            addr_rw_reg   <= 8'd0;
            wr_data_reg   <= 8'd0;
            rd_shift      <= 8'd0;
            data_rd       <= 8'd0;
            scl_drive_low <= 1'b0;
            sda_drive_low <= 1'b0;
            busy          <= 1'b0;
            done          <= 1'b0;
            ack_error     <= 1'b0;
        end else begin
            done <= 1'b0; // Default: single-cycle pulse

            if (state == ST_IDLE) begin
                scl_drive_low <= 1'b0;
                sda_drive_low <= 1'b0;
                busy          <= 1'b0;
                phase         <= 2'd0;

                if (start) begin
                    addr_rw_reg <= {slave_addr, rw};
                    wr_data_reg <= data_wr;
                    bit_cnt     <= 3'd7;
                    ack_error   <= 1'b0;
                    busy        <= 1'b1;
                    state       <= ST_START;
                end
            end else if (q_tick) begin
                case (state)
                    // START: SDA falls 1 -> 0 while SCL stays HIGH (1)
                    ST_START: begin
                        case (phase)
                            2'd0: begin
                                scl_drive_low <= 1'b0; // SCL = 1
                                sda_drive_low <= 1'b0; // SDA = 1
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                sda_drive_low <= 1'b1; // SDA drops 1 -> 0 (START!)
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                phase <= 2'd3;         // Hold START
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1; // Drop SCL = 0
                                phase <= 2'd0;
                                state <= ST_ADDR;
                            end
                        endcase
                    end

                    // Send 7-bit Address + R/W bit (MSB first)
                    ST_ADDR: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= ~addr_rw_reg[bit_cnt]; // Change SDA while SCL=0
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0; // Release SCL = 1
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                phase <= 2'd3;         // Slave samples SDA here
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1; // Drop SCL = 0
                                phase <= 2'd0;
                                if (bit_cnt == 3'd0)
                                    state <= ST_ACK_ADDR;
                                else
                                    bit_cnt <= bit_cnt - 3'd1;
                            end
                        endcase
                    end

                    // 9th clock after Address: Master releases SDA, reads Slave ACK
                    ST_ACK_ADDR: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= 1'b0; // Release SDA (1'bz)
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0; // Release SCL = 1
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                ack_error <= sda_in;   // 0 = ACK, 1 = NACK
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1; // Drop SCL = 0
                                phase <= 2'd0;
                                bit_cnt <= 3'd7;
                                if (ack_error)
                                    state <= ST_STOP;  // Abort if no slave answered
                                else if (addr_rw_reg[0] == 1'b0)
                                    state <= ST_WRITE;
                                else
                                    state <= ST_READ;
                            end
                        endcase
                    end

                    // Write 8 data bits to slave (MSB first)
                    ST_WRITE: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= ~wr_data_reg[bit_cnt];
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0;
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1;
                                phase <= 2'd0;
                                if (bit_cnt == 3'd0)
                                    state <= ST_ACK_WRITE;
                                else
                                    bit_cnt <= bit_cnt - 3'd1;
                            end
                        endcase
                    end

                    // 9th clock after Write Data: check Slave ACK
                    ST_ACK_WRITE: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= 1'b0; // Release SDA
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0;
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                if (sda_in == 1'b1)
                                    ack_error <= 1'b1;
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1;
                                phase <= 2'd0;
                                state <= ST_STOP;
                            end
                        endcase
                    end

                    // Read 8 data bits from slave (MSB first)
                    ST_READ: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= 1'b0; // Keep SDA released
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0; // Release SCL = 1
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                rd_shift[bit_cnt] <= sda_in; // Sample SDA in center of SCL=1
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1; // Drop SCL = 0
                                phase <= 2'd0;
                                if (bit_cnt == 3'd0) begin
                                    data_rd <= rd_shift;
                                    state   <= ST_NACK_READ;
                                end else begin
                                    bit_cnt <= bit_cnt - 3'd1;
                                end
                            end
                        endcase
                    end

                    // 9th clock after Read Data: Master sends NACK (1) to end read
                    ST_NACK_READ: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= 1'b0; // Leave SDA = 1 (NACK)
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0;
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                scl_drive_low <= 1'b1;
                                phase <= 2'd0;
                                state <= ST_STOP;
                            end
                        endcase
                    end

                    // STOP: SDA rises 0 -> 1 while SCL stays HIGH (1)
                    ST_STOP: begin
                        case (phase)
                            2'd0: begin
                                sda_drive_low <= 1'b1; // Pull SDA = 0 while SCL = 0
                                phase <= 2'd1;
                            end
                            2'd1: begin
                                scl_drive_low <= 1'b0; // Release SCL = 1 while SDA = 0
                                phase <= 2'd2;
                            end
                            2'd2: begin
                                sda_drive_low <= 1'b0; // SDA rises 0 -> 1 (STOP!)
                                phase <= 2'd3;
                            end
                            2'd3: begin
                                busy  <= 1'b0;
                                done  <= 1'b1;
                                phase <= 2'd0;
                                state <= ST_IDLE;
                            end
                        endcase
                    end

                    default: state <= ST_IDLE;
                endcase
            end
        end
    end

endmodule
