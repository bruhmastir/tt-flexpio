; FlexPIO example: full-duplex UART echo that answers in upper case, 115200 baud 8N1 at 60 MHz.
; Core 0 runs uart_full_duplex_rx.asm unchanged (RX on pin 1, each byte to core 1 through the
; mailbox); this file is core 1 (page 1): it turns a-z into A-Z and transmits on pin 0.
; Same wiring as uart_echo.asm (TX pin 0, RX pin 1), but the receiver keeps listening while the
; answer goes out, so bytes can arrive back to back. Load with pin owners = 0x01 (pin 0 to
; core 1) and both cores enabled.
;
; Timing: start bit = OUT_I + DELAY 519 + OUT_S setup = 521 cycles, as in the bridge. The stop bit
; is OUT_I + DELAY 518 + JMP + RECV + the case test (5 or 6 cycles): 527 or 528 cycles, a little
; long, which a UART receiver accepts (the next start bit just comes later).

.equ TX, 0

        LDI   R6, 0x02          ; N = 0x0209 = 521 clocks per bit
        LDI   R7, 0x09
        RATE  R6, R7
        LDI   R2, 0x61          ; 'a'
        LDI   R3, 26            ; letters in a-z
        LDI   R4, 0x20          ; 'a' - 'A'
        OUT_I 1, 0x01           ; TX idles high
tx_lp:  RECV  R1, 0             ; wait for a byte from core 0
        SUB   R5, R1, R2        ; R5 < 26 (unsigned) only for a-z
        LDI   R7, send
        JMPB  R7, R5, R3, GE    ; not a lower-case letter: send it as it is
        SUB   R1, R1, R4
send:   OUT_I 0, 0x01           ; start bit
        DELAY 519
        OUT_S R1, TX, 8
        OUT_I 1, 0x01           ; stop bit
        DELAY 518
        JMP   tx_lp
