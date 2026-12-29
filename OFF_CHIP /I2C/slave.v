`timescale 1ns / 1ps

// ============================================================================
// Synthesizable I2C Slave Controller (Artix-7 FPGA Ready)
// - Clocked by the FPGA system clock (no asynchronous SCL clocking!)
// - Uses 3-FF synchronizers for clean edge & START/STOP detection
// - Supports 7-bit addressing, Write (Master -> Slave), and Read (Slave -> Master)
// ============================================================================
module i2c_slave #(
    parameter [6:0] SLAVE_ADDR = 7'h50 // 7-bit I2C address of this slave
)(
    input  wire       clk,              // Artix-7 system clock (e.g. 100 MHz)
    input  wire       rst,              // Active-high synchronous reset
    input  wire [7:0] data_to_master,   // Byte sent to Master when Master reads
    output reg  [7:0] data_from_master, // Last byte received when Master writes
    output reg        data_valid,       // 1-clk pulse when data_from_master updates
    input  wire       scl,              // External I2C clock pin
    inout  wire       sda               // External I2C data pin (open-drain)
);

    // Open-drain SDA driver (pulls LOW only when sda_drive_low == 1)
    reg sda_drive_low;
    assign sda = sda_drive_low ? 1'b0 : 1'bz;

    // ------------------------------------------------------------------------
    // 1. 3-Flip-Flop Synchronizers + Edge Detectors
    //    sync[0]: async capture | sync[1]: clean current | sync[2]: previous clk
    // ------------------------------------------------------------------------
    reg [2:0] scl_sync;
    reg [2:0] sda_sync;

    always @(posedge clk) begin
        if (rst) begin
            scl_sync <= 3'b111;
            sda_sync <= 3'b111;
        end else begin
            scl_sync <= {scl_sync[1:0], scl};
            sda_sync <= {sda_sync[1:0], sda};
        end
    end

    wire scl_in   = scl_sync[1];
    wire scl_prev = scl_sync[2];
    wire sda_in   = sda_sync[1];
    wire sda_prev = sda_sync[2];

    wire scl_rise = (scl_in == 1'b1) && (scl_prev == 1'b0);
    wire scl_fall = (scl_in == 1'b0) && (scl_prev == 1'b1);
    wire sda_rise = (sda_in == 1'b1) && (sda_prev == 1'b0);
    wire sda_fall = (sda_in == 1'b0) && (sda_prev == 1'b1);

    // START = SDA falls while SCL is HIGH; STOP = SDA rises while SCL is HIGH
    wire start_cond = sda_fall && scl_in && scl_prev;
    wire stop_cond  = sda_rise && scl_in && scl_prev;

    // ------------------------------------------------------------------------
    // 2. Slave FSM States
    // ------------------------------------------------------------------------
    localparam [3:0]
        ST_IDLE                = 4'd0,
        ST_ADDR                = 4'd1,
        ST_ACK_ADDR_WAIT_FALL  = 4'd2,
        ST_ACK_ADDR_HOLD       = 4'd3,
        ST_WRITE_DATA          = 4'd4,
        ST_ACK_DATA_WAIT_FALL  = 4'd5,
        ST_ACK_DATA_HOLD       = 4'd6,
        ST_READ_DATA           = 4'd7,
        ST_MASTER_ACK          = 4'd8;

    reg [3:0] state;
    reg [2:0] bit_cnt;
    reg [7:0] addr_shift;
    reg       rw_bit;
    reg [7:0] rx_shift;
    reg [7:0] tx_byte;
    reg       master_ack;

    always @(posedge clk) begin
        if (rst) begin
            state            <= ST_IDLE;
            bit_cnt          <= 3'd7;
            addr_shift       <= 8'd0;
            rw_bit           <= 1'b0;
            rx_shift         <= 8'd0;
            tx_byte          <= 8'd0;
            master_ack       <= 1'b0;
            data_from_master <= 8'd0;
            data_valid       <= 1'b0;
            sda_drive_low    <= 1'b0;
        end else begin
            data_valid <= 1'b0; // Single-cycle pulse by default

            // START or Repeated START always restarts address reception
            if (start_cond) begin
                state         <= ST_ADDR;
                bit_cnt       <= 3'd7;
                sda_drive_low <= 1'b0;
            end
            // STOP always releases bus and returns to IDLE
            else if (stop_cond) begin
                state         <= ST_IDLE;
                sda_drive_low <= 1'b0;
            end else begin
                case (state)
                    ST_IDLE: begin
                        sda_drive_low <= 1'b0;
                    end

                    // Receive 7-bit address + R/W bit on SCL rising edges
                    ST_ADDR: begin
                        if (scl_rise) begin
                            addr_shift[bit_cnt] <= sda_in;
                            if (bit_cnt == 3'd0) begin
                                rw_bit <= sda_in;
                                // addr_shift[7:1] already holds the 7 address bits
                                if (addr_shift[7:1] == SLAVE_ADDR)
                                    state <= ST_ACK_ADDR_WAIT_FALL;
                                else
                                    state <= ST_IDLE; // Not for us
                            end else begin
                                bit_cnt <= bit_cnt - 3'd1;
                            end
                        end
                    end

                    // Wait for SCL to fall before pulling SDA LOW for ACK
                    ST_ACK_ADDR_WAIT_FALL: begin
                        if (scl_fall) begin
                            sda_drive_low <= 1'b1; // Drive ACK (0)
                            state         <= ST_ACK_ADDR_HOLD;
                        end
                    end

                    // Hold ACK for the 9th clock, then switch to Write or Read
                    ST_ACK_ADDR_HOLD: begin
                        if (scl_fall) begin
                            bit_cnt <= 3'd7;
                            if (rw_bit == 1'b0) begin
                                sda_drive_low <= 1'b0; // Release SDA for Master write
                                state         <= ST_WRITE_DATA;
                            end else begin
                                tx_byte       <= data_to_master;
                                sda_drive_low <= ~data_to_master[7]; // Put MSB on SDA
                                state         <= ST_READ_DATA;
                            end
                        end
                    end

                    // Master -> Slave: sample 8 data bits on SCL rising edges
                    ST_WRITE_DATA: begin
                        if (scl_rise) begin
                            rx_shift[bit_cnt] <= sda_in;
                            if (bit_cnt == 3'd0) begin
                                data_from_master <= {rx_shift[7:1], sda_in};
                                data_valid       <= 1'b1;
                                state            <= ST_ACK_DATA_WAIT_FALL;
                            end else begin
                                bit_cnt <= bit_cnt - 3'd1;
                            end
                        end
                    end

                    // Wait for SCL fall to pull SDA LOW for data ACK
                    ST_ACK_DATA_WAIT_FALL: begin
                        if (scl_fall) begin
                            sda_drive_low <= 1'b1; // Drive ACK (0)
                            state         <= ST_ACK_DATA_HOLD;
                        end
                    end

                    // Hold data ACK for 9th clock, then release SDA
                    ST_ACK_DATA_HOLD: begin
                        if (scl_fall) begin
                            sda_drive_low <= 1'b0;
                            bit_cnt       <= 3'd7;
                            state         <= ST_WRITE_DATA;
                        end
                    end

                    // Slave -> Master: update SDA on each SCL falling edge
                    ST_READ_DATA: begin
                        if (scl_fall) begin
                            if (bit_cnt == 3'd0) begin
                                sda_drive_low <= 1'b0; // Release SDA for Master ACK/NACK
                                state         <= ST_MASTER_ACK;
                            end else begin
                                bit_cnt       <= bit_cnt - 3'd1;
                                sda_drive_low <= ~tx_byte[bit_cnt - 3'd1];
                            end
                        end
                    end

                    // 9th clock during Read: check whether Master sent ACK (0) or NACK (1)
                    ST_MASTER_ACK: begin
                        if (scl_rise) begin
                            master_ack <= ~sda_in; // 1 = Master ACK, 0 = Master NACK
                        end else if (scl_fall) begin
                            if (master_ack) begin
                                tx_byte       <= data_to_master;
                                sda_drive_low <= ~data_to_master[7];
                                bit_cnt       <= 3'd7;
                                state         <= ST_READ_DATA;
                            end else begin
                                sda_drive_low <= 1'b0;
                                state         <= ST_IDLE;
                            end
                        end
                    end

                    default: state <= ST_IDLE;
                endcase
            end
        end
    end

endmodule
