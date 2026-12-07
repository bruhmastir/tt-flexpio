; FlexPIO example: UART echo, 115200 baud 8N1 at 60 MHz.
; Receives a byte on pin 1 (RX) and sends it back on pin 0 (TX). The last byte stays in R1.
; Assemble:  python3 assembler.py uart_echo.asm uart_echo.hex
;
; Receive timing (the start-bit edge on the pad is cycle 0, one bit = 521 cycles):
;   cycle ~2     the edge reaches uio_sync2 (2 sync flops); WAIT sees RX = 0 and releases
;   cycle 3      DELAY 519 starts, runs cycles 3..521
;   cycle 522    IN_S setup cycle; shifting starts at 523
;   bit 0 is sampled at count 260 (= floor(521/2)) of its period: cycle 523 + 260 = 783,
;   which sees the pad as it was 2 cycles earlier: cycle 781 = 1.5 bits = middle of data bit 0.
;   Each later bit is sampled 521 cycles after the previous one, so every bit is read mid-bit.
;
; v3: the program claims its two uio pins first (all pins are free after reset), the bit period is
; one RATE immediate, and the start-bit WAIT takes its pattern and mask as immediates. The cycle
; counts are unchanged from v2. Each received byte is also stored in the data memory at RXBUF + n
; (n = R2, wrapping at 256), so the host can read the bytes with READ_DMEM while the core runs.
;
; Limit: one core does one thing at a time, so while it echoes a byte it is not listening.
; The sender must leave about one frame of idle time between bytes (fine for typing in a terminal).

.equ TX, 0
.equ RX, 1
.equ RXBUF, 0x300

        PINOWN R3, UIO, CLAIM, 0x03   ; TX and RX
        RATE  521               ; 521 clocks per bit
        LDI   R2, 0             ; bytes received
        OUT_I 1, 0x01           ; TX idles high

loop:   WAIT  UIO, 0x00, 0x02   ; start bit: wait for RX low
        DELAY 519               ; skip the start bit (see timing above)
        IN_S  R1, RX, 8         ; 8 data bits, LSB first, each sampled mid-bit
                                ; IN_S ends half a bit into the stop bit: RX is high again

        OUT_I 0, 0x01           ; echo: start bit (OUT_I + STORE + DELAY 518 + OUT_S setup = 521 cycles)
        STORE R1, [RXBUF + R2]+ ; keep the byte for the host (R2 += 1)
        DELAY 518
        OUT_S R1, TX, 8
        OUT_I 1, 0x01           ; stop bit: OUT_I (1) + AND (1) + DELAY (517) + JMP (2) = 521 cycles, then WAIT keeps TX high while idle
        AND   R2, R2, 0xFF      ; wrap the buffer index
        DELAY 517
        JMP   loop
