`timescale 1ns / 1ps

// ============================================================================
// Top-Level: I2C Master <---> I2C Slave + Ultrasonic Sensor + Built-in Buzzer
//
// How the signals are connected in Verilog:
//   1. Sensor (`u_sensor`) connects to physical `trig` & `echo`, outputs `dist_cm`
//   2. Slave  (`u_slave`)  takes `dist_cm` into `data_to_master`,
//                          outputs `slave_cmd` (`data_from_master`) -> drives `buzzer` & `led_near`
//   3. Master (`u_master`) connects ONLY to `m_scl`, `m_sda` (jumper to `s_scl`, `s_sda`):
//        - Every 60 ms, Master READS `dist_cm` from Slave over I2C
//        - Checks if `dist_cm < 20`
//        - Master WRITES `0x01` (ON) or `0x00` (OFF) back to Slave over I2C!
// ============================================================================
module top_i2c_ultrasonic_buzzer #(
    parameter integer CLK_FREQ       = 50_000_000, // 50 MHz or 100 MHz
    parameter integer I2C_FREQ       = 100_000,    // 100 kHz I2C
    parameter integer DIST_CM_THRESH = 20,         // Beep when closer than 20 cm
    parameter integer PASSIVE_BUZZER = 1           // 0 = Active buzzer, 1 = Passive (2 kHz)
)(
    input  wire clk,
    input  wire rst,
    // Ultrasonic sensor pins
    output wire trig,
    input  wire echo,
    // Built-in board outputs
    output wire buzzer,
    output wire led_near,
    output wire led_ack_error,
    // Physical I2C Pmod pins (connect m_scl <-> s_scl and m_sda <-> s_sda)
    inout  wire m_scl,
    inout  wire m_sda,
    input  wire s_scl,
    inout  wire s_sda
);

    localparam integer POLL_CYCLES   = (CLK_FREQ / 1000) * 60; // Poll every 60 ms
    localparam integer TONE_HALF_CYC = CLK_FREQ / 4000;        // 2 kHz tone

    // ========================================================================
    // 1. MASTER SIDE: Poll Slave over I2C (Read distance -> Write buzzer cmd)
    // ========================================================================
    reg        m_start;
    reg        m_rw;
    reg  [7:0] m_data_wr;
    wire [7:0] m_data_rd;
    wire       m_busy;
    wire       m_done;

    i2c_master #(
        .CLK_FREQ(CLK_FREQ),
        .I2C_FREQ(I2C_FREQ)
    ) u_master (
        .clk        (clk),
        .rst        (rst),
        .start      (m_start),
        .rw         (m_rw),
        .slave_addr (7'h50),
        .data_wr    (m_data_wr),
        .data_rd    (m_data_rd),
        .busy       (m_busy),
        .done       (m_done),
        .ack_error  (led_ack_error),
        .scl        (m_scl),          // <--- Master I2C Clock pin
        .sda        (m_sda)           // <--- Master I2C Data pin
    );

    // Master Coordinator FSM
    localparam [1:0]
        CTRL_WAIT       = 2'd0,
        CTRL_WAIT_READ  = 2'd1,
        CTRL_WAIT_WRITE = 2'd2;

    reg [1:0]  ctrl_state;
    reg [23:0] poll_cnt;
    wire       poll_tick = (poll_cnt == POLL_CYCLES - 1);

    always @(posedge clk) begin
        if (rst)
            poll_cnt <= 24'd0;
        else if (poll_tick)
            poll_cnt <= 24'd0;
        else
            poll_cnt <= poll_cnt + 24'd1;
    end

    always @(posedge clk) begin
        if (rst) begin
            ctrl_state <= CTRL_WAIT;
            m_start    <= 1'b0;
            m_rw       <= 1'b1;
            m_data_wr  <= 8'd0;
        end else begin
            m_start <= 1'b0; // Single-cycle pulse

            case (ctrl_state)
                CTRL_WAIT: begin
                    if (poll_tick && !m_busy) begin
                        m_rw       <= 1'b1; // Step 1: READ distance from Slave
                        m_start    <= 1'b1;
                        ctrl_state <= CTRL_WAIT_READ;
                    end
                end

                CTRL_WAIT_READ: begin
                    if (m_done) begin
                        // Step 2: Check distance (< 20 cm) and WRITE command to Slave
                        m_rw <= 1'b0;
                        if (!led_ack_error && (m_data_rd > 8'd0) && (m_data_rd < DIST_CM_THRESH))
                            m_data_wr <= 8'h01; // Buzzer ON
                        else
                            m_data_wr <= 8'h00; // Buzzer OFF
                        m_start    <= 1'b1;
                        ctrl_state <= CTRL_WAIT_WRITE;
                    end
                end

                CTRL_WAIT_WRITE: begin
                    if (m_done)
                        ctrl_state <= CTRL_WAIT;
                end

                default: ctrl_state <= CTRL_WAIT;
            endcase
        end
    end

    // ========================================================================
    // 2. SLAVE SIDE: Ultrasonic Sensor (`u_sensor`) + I2C Slave (`u_slave`)
    // ========================================================================
    wire [7:0] dist_cm;
    wire [7:0] slave_cmd;
    wire       slave_cmd_valid;

    ultrasonic_cm #(
        .CLK_FREQ(CLK_FREQ)
    ) u_sensor (
        .clk     (clk),
        .rst     (rst),
        .echo    (echo),    // <--- Physical Ultrasonic ECHO pin
        .trig    (trig),    // <--- Physical Ultrasonic TRIG pin
        .dist_cm (dist_cm)  // <--- Goes ONLY to Slave!
    );

    i2c_slave #(
        .SLAVE_ADDR(7'h50)
    ) u_slave (
        .clk              (clk),
        .rst              (rst),
        .data_to_master   (dist_cm),         // <--- Slave sends sensor distance to Master
        .data_from_master (slave_cmd),       // <--- Slave receives buzzer ON/OFF from Master
        .data_valid       (slave_cmd_valid),
        .scl              (s_scl),           // <--- Slave I2C Clock pin
        .sda              (s_sda)            // <--- Slave I2C Data pin
    );

    // ========================================================================
    // 3. BUILT-IN BUZZER & LED (Controlled by Slave's received I2C command!)
    // ========================================================================
    reg [15:0] tone_cnt;
    reg        tone_2khz;

    always @(posedge clk) begin
        if (rst) begin
            tone_cnt  <= 16'd0;
            tone_2khz <= 1'b0;
        end else if (tone_cnt >= TONE_HALF_CYC - 1) begin
            tone_cnt  <= 16'd0;
            tone_2khz <= ~tone_2khz;
        end else begin
            tone_cnt <= tone_cnt + 16'd1;
        end
    end

    wire buzzer_on = slave_cmd[0];
    assign led_near = buzzer_on;
//    assign buzzer   = (PASSIVE_BUZZER != 1) ? (buzzer_on ? tone_2khz : 1'b0) : buzzer_on;
assign buzzer = buzzer_on ? tone_2khz : 1'b0;

endmodule
