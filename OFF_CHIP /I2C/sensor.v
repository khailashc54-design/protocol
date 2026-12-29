`timescale 1ns / 1ps

// ============================================================================
// Ultrasonic Distance Measurer (HC-SR04 -> Distance in cm)
// - Sends a 10 us trigger pulse every 60 ms on `trig`.
// - Measures `echo` HIGH pulse width and converts it to 8-bit `dist_cm`
//   (1 cm = 58 us round-trip, capped at 255 cm).
// ============================================================================
module ultrasonic_cm #(
    parameter integer CLK_FREQ = 50_000_000 // Set to 50_000_000 or 100_000_000
)(
    input  wire       clk,
    input  wire       rst,
    input  wire       echo,
    output reg        trig,
    output reg  [7:0] dist_cm
);

    localparam integer CLKS_PER_US   = CLK_FREQ / 1_000_000;
    localparam integer TRIG_CYCLES   = 10 * CLKS_PER_US;       // 10 us pulse
    localparam integer PERIOD_CYCLES = (CLK_FREQ / 1000) * 60; // 60 ms cycle

    // 3-FF synchronizer + edge detection on `echo`
    reg [2:0] echo_sync;
    always @(posedge clk) begin
        if (rst)
            echo_sync <= 3'b000;
        else
            echo_sync <= {echo_sync[1:0], echo};
    end

    wire echo_in   = echo_sync[1];
    wire echo_prev = echo_sync[2];
    wire echo_rise = (echo_in == 1'b1) && (echo_prev == 1'b0);
    wire echo_fall = (echo_in == 1'b0) && (echo_prev == 1'b1);

    // 60 ms trigger generator
    reg [23:0] period_cnt;
    wire       new_cycle = (period_cnt == PERIOD_CYCLES - 1);

    always @(posedge clk) begin
        if (rst) begin
            period_cnt <= 24'd0;
            trig       <= 1'b0;
        end else begin
            if (new_cycle)
                period_cnt <= 24'd0;
            else
                period_cnt <= period_cnt + 24'd1;

            trig <= (period_cnt < TRIG_CYCLES);
        end
    end

    // Convert echo HIGH duration to cm (58 us per cm, no division needed)
    reg        measuring;
    reg [7:0]  us_cnt;
    reg [5:0]  cm_sub_cnt; // 0..57 us
    reg [7:0]  cm_cnt;

    always @(posedge clk) begin
        if (rst) begin
            measuring  <= 1'b0;
            us_cnt     <= 8'd0;
            cm_sub_cnt <= 6'd0;
            cm_cnt     <= 8'd0;
            dist_cm    <= 8'd255;
        end else if (new_cycle) begin
            measuring  <= 1'b0;
            us_cnt     <= 8'd0;
            cm_sub_cnt <= 6'd0;
            cm_cnt     <= 8'd0;
        end else if (echo_rise) begin
            measuring  <= 1'b1;
            us_cnt     <= 8'd0;
            cm_sub_cnt <= 6'd0;
            cm_cnt     <= 8'd0;
        end else if (measuring) begin
            if (echo_fall) begin
                measuring <= 1'b0;
                // Ignore <10 us glitches
                if (cm_cnt == 8'd0 && cm_sub_cnt < 6'd10)
                    dist_cm <= 8'd255;
                else
                    dist_cm <= (cm_cnt == 8'd0) ? 8'd1 : cm_cnt;
            end else if (us_cnt == CLKS_PER_US - 1) begin
                us_cnt <= 8'd0;
                if (cm_sub_cnt == 6'd57) begin
                    cm_sub_cnt <= 6'd0;
                    if (cm_cnt < 8'd254) begin
                        cm_cnt <= cm_cnt + 8'd1;
                    end else begin
                        // Out of range (>255 cm)
                        measuring <= 1'b0;
                        dist_cm   <= 8'd255;
                    end
                end else begin
                    cm_sub_cnt <= cm_sub_cnt + 6'd1;
                end
            end else begin
                us_cnt <= us_cnt + 8'd1;
            end
        end
    end

endmodule
