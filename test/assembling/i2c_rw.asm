; FlexPIO example: I2C master in firmware (bit-banged), fast mode (<= 400 kHz) at 60 MHz.
; Writes 0x3C to the device at address 0x50, then reads one byte back from it.
; Result: R1 = byte read, R6 = 0 if every byte was ACKed (any NACK sets bit 0).
; Assemble:  python3 assembler.py i2c_rw.asm i2c_rw.hex
;
; Pins: 0 = SDA, 1 = SCL. Both are open-drain: the chip only ever pulls a line low or releases it;
; external pull-up resistors make it high. Other pins are released too (this example owns the port).
;
; Open-drain trick: "OUT_P R0, R5, Z" with R0 = 0 drives 0 on the pins set in R5 and releases (Z)
; every other pin. So R5 is simply "which lines are pulled low":
;     R5 = 3  SDA low, SCL low        R5 = 2  SDA high, SCL low
;     R5 = 1  SDA low, SCL high       R5 = 0  both released (high)
;
; Clock stretching: after releasing SCL the program WAITs until SCL really is high, so a slave
; can hold SCL low as long as it needs.
;
; Fast-mode timing (spec: SCL low >= 1.3 us = 78 clocks, high >= 0.6 us = 36 clocks, period >= 2.5 us = 150):
; SCL low = LOW + 0..12 cycles (90..102 in simulation; a 0 bit is 2 cycles longer than a 1 bit
;           because of its extra JMP, and every jump takes 2 cycles, taken or not).
; SCL high = HIGH + about 6 (WAIT sees SCL high about 3 cycles after release; 56 at the least).
; About 160 clocks per bit = 375 kHz. test_i2c checks the minimum low and high times.
;
; Registers: R0 = 0 (always, in v3), R1 = byte, R2 = bit counter, R3 = 1 (also the SDA mask for
;            IN_P), R5 = lines pulled low, R6 = NACK flags, R7 = scratch / sampled SDA
; v3 port: BRBIT tests the bit and DJNZ counts the bits (v2 needed LDI + JMPA for each), so the
; program is 93 words instead of 98 and every bit is 2 cycles shorter; the timing below still holds.

.equ LOW,  90
.equ HIGH, 50

        PINOWN R7, UIO, CLAIM, 0x03   ; v3: claim SDA and SCL (all pins are free after reset)
        LDI   R3, 1
        LDI   R6, 0
        LDI   R5, 0
        OUT_P R0, R5, Z         ; bus idle: both lines released
        DELAY LOW

        CALL  start             ; write 0x3C to device 0x50
        LDI   R1, 0xA0          ; address 0x50, write
        CALL  send_byte
        LDI   R1, 0x3C
        CALL  send_byte
        CALL  stop

        CALL  start             ; read one byte from device 0x50
        LDI   R1, 0xA1          ; address 0x50, read
        CALL  send_byte
        CALL  recv_byte
        CALL  stop
park:   JMP   park

; START: SDA falls while SCL is high. Ends with both low.
start:  LDI   R5, 1
        OUT_P R0, R5, Z
        DELAY HIGH
        LDI   R5, 3
        OUT_P R0, R5, Z
        DELAY LOW
        RET

; STOP: SDA rises while SCL is high. Ends with the bus idle.
stop:   LDI   R5, 3
        OUT_P R0, R5, Z
        DELAY LOW
        LDI   R5, 1             ; release SCL
        OUT_P R0, R5, Z
        LDI   R7, 2
        WAIT  R7, R7            ; clock stretching
        DELAY HIGH
        LDI   R5, 0             ; release SDA: STOP
        OUT_P R0, R5, Z
        DELAY LOW
        RET

; Send R1, MSB first, then clock in the ACK bit (SDA 0 = ACK) and OR it into R6.
send_byte:
        LDI   R2, 8
sb_bit: BRBIT R1, 7, 1, sb_one
        LDI   R5, 3             ; bit 0: SDA low (SCL low)
        JMP   sb_clk
sb_one: LDI   R5, 2             ; bit 1: SDA released (SCL low)
sb_clk: OUT_P R0, R5, Z
        DELAY LOW
        AND   R5, R5, R3        ; release SCL, keep SDA
        OUT_P R0, R5, Z
        LDI   R7, 2
        WAIT  R7, R7            ; clock stretching
        DELAY HIGH
        OR    R5, R5, R7        ; SCL low again
        OUT_P R0, R5, Z
        ADD   R1, R1, R1        ; next bit into position 7
        DJNZ  R2, sb_bit

        LDI   R5, 2             ; ACK clock: release SDA, SCL low
        OUT_P R0, R5, Z
        DELAY LOW
        LDI   R5, 0             ; release SCL
        OUT_P R0, R5, Z
        LDI   R7, 2
        WAIT  R7, R7
        DELAY HIGH
        IN_P  R7, R3            ; R7 = SDA: 0 = ACK, 1 = NACK
        OR    R6, R6, R7
        LDI   R5, 2             ; SCL low, SDA still released
        OUT_P R0, R5, Z
        DELAY LOW
        RET

; Receive a byte into R1, MSB first, then send NACK (last byte of the read).
recv_byte:
        LDI   R1, 0
        LDI   R2, 8
rb_bit: LDI   R5, 2             ; SCL low, SDA released (the slave drives it)
        OUT_P R0, R5, Z
        DELAY LOW
        LDI   R5, 0             ; release SCL
        OUT_P R0, R5, Z
        LDI   R7, 2
        WAIT  R7, R7
        DELAY HIGH
        IN_P  R7, R3            ; sample SDA
        ADD   R1, R1, R1
        OR    R1, R1, R7
        DJNZ  R2, rb_bit

        LDI   R5, 2             ; NACK clock: SDA released (high), SCL low
        OUT_P R0, R5, Z
        DELAY LOW
        LDI   R5, 0
        OUT_P R0, R5, Z
        LDI   R7, 2
        WAIT  R7, R7
        DELAY HIGH
        LDI   R5, 2
        OUT_P R0, R5, Z
        DELAY LOW
        RET
