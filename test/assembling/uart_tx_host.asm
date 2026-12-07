; FlexPIO v3 example: UART transmit of data the host writes into the data memory, 115200 baud 8N1
; at 60 MHz, on uio0. Shows the v3 host data path: the program is loaded once, then the host sends
; any number of messages with WRITE_DMEM while the core runs; nothing is reloaded.
;
; Protocol in the data memory:
;   COUNT (word at 0x000): number of bytes to send (1..1023); the host writes it LAST
;   DATA  (0x002 ...):     the bytes
; The core waits for COUNT != 0, sends the bytes, then writes COUNT = 0: the host can poll it with
; READ_DMEM to know the message is out and the buffer is free.
;
; Frame timing (one bit = 521 clocks), as in uart_echo.asm:
;   start bit: OUT_I (1) + DELAY 519 + OUT_S setup (1) = 521
;   stop bit:  OUT_I (1) + DELAY 516 + LOAD (2) + DJNZ (2) = 521, then the next start bit

.equ TX,    0
.equ COUNT, 0x000
.equ DATA,  0x002

        PINOWN R5, UIO, CLAIM, 0x01   ; TX
        RATE  521
        OUT_I 1, 0x01           ; TX idles high
idle:   LOAD.W R3, [COUNT]
        BR    EQ, R3, 0, idle
        LDI   R2, DATA
        LOAD  R1, [R2]+
frame:  OUT_I 0, 0x01           ; start bit
        DELAY 519
        OUT_S R1, TX, 8
        OUT_I 1, 0x01           ; stop bit
        DELAY 516
        LOAD  R1, [R2]+         ; next byte
        DJNZ  R3, frame
        STORE.W R0, [COUNT]     ; done: the host may write the next message
        JMP   idle
