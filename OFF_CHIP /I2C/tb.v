`timescale 1ns / 1ps

module tb_i2c_ultrasonic;

    reg  clk  = 0;
    reg  rst  = 1;
    reg  echo = 0;
    wire trig;
    wire buzzer;
    wire led_near;
    wire led_ack_error;

    // Physical I2C wires with pull-up resistors
    wire scl;
    wire sda;
    pullup (scl);
    pullup (sda);

    // 50 MHz clock (20 ns period)
    always #10 clk = ~clk;

    top_i2c_ultrasonic_buzzer #(
        .CLK_FREQ(50_000_000),
        .I2C_FREQ(100_000),
        .DIST_CM_THRESH(20),
        .PASSIVE_BUZZER(0)
    ) dut (
        .clk           (clk),
        .rst           (rst),
        .trig          (trig),
        .echo          (echo),
        .buzzer        (buzzer),
        .led_near      (led_near),
        .led_ack_error (led_ack_error),
        .m_scl         (scl),
        .m_sda         (sda),
        .s_scl         (scl),
        .s_sda         (sda)
    );

    initial begin
        #100;
        rst = 0;

        // 1. Wait for 1st TRIG pulse (~10 us), simulate hand at ~10 cm (580 us echo)
        @(posedge trig);
        @(negedge trig);
        #5000;
        echo = 1;
        #580_000;
        echo = 0;

        // Wait until first 60 ms I2C poll finishes (~60.5 ms)
        #61_000_000;
        $display("TEST 1 (10 cm): dist_cm=%0d, buzzer=%b, led_near=%b, ack_error=%b (expected buzzer=1)",
                 dut.dist_cm, buzzer, led_near, led_ack_error);

        // 2. Wait for 2nd TRIG pulse, simulate hand at ~35 cm (2030 us echo)
        @(posedge trig);
        @(negedge trig);
        #5000;
        echo = 1;
        #2_030_000;
        echo = 0;

        // Wait until next 60 ms I2C poll finishes
        #61_000_000;
        $display("TEST 2 (35 cm): dist_cm=%0d, buzzer=%b, led_near=%b, ack_error=%b (expected buzzer=0)",
                 dut.dist_cm, buzzer, led_near, led_ack_error);

        $display("I2C + Ultrasonic + Buzzer simulation finished!");
        $finish;
    end

endmodule
