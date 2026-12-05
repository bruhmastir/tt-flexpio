; FlexPIO example: full-duplex UART bridge on two cores, 115200 baud 8N1 at 60 MHz.
; Core 0 only receives (RX on pin 1) and passes each byte to core 1 through the mailbox;
; core 1 only transmits (TX on pin 4, owned by core 1). Load with pin owners = 0x10 and both
; cores enabled. Assemble:  python3 assembler.py uart_full_duplex.asm uart_full_duplex.hex
;
; Unlike uart_echo.asm (one core: it cannot listen while it sends), core 0 is back at its WAIT
; half a bit before the next start bit can come, so bytes can arrive back to back. The 2-deep
; queue soaks up a sender running up to a few percent fast.
;
; Receive timing: as uart_echo.asm. IN_S ends about half a bit into the stop bit at the nominal
; rate, but earlier than the stop bit with a slow sender, so the loop waits for RX high before it
; looks for the next start bit. WAIT + SEND + JMP take 4 cycles, far less than the half bit left.
; Transmit timing: start bit = OUT_I + DELAY 519 + OUT_S setup = 521 cycles; stop bit = OUT_I +
; DELAY 518 + JMP (2) = 521 cycles, plus 1 for the RECV when a byte is already waiting.

.equ RX, 1
.equ TX, 4

; ---- core 0: receiver ----
        LDI   R6, 0x02          ; N = 0x0209 = 521 clocks per bit
        LDI   R7, 0x09
        RATE  R6, R7
        LDI   R4, 0x00          ; WAIT pattern: RX = 0 ...
        LDI   R5, 0x02          ; ... looking only at pin 1
rx_lp:  WAIT  R4, R5            ; start bit
        DELAY 519               ; skip the start bit
        IN_S  R1, RX, 8         ; 8 data bits, each sampled mid-bit
        WAIT  R5, R5            ; RX high again (stop bit): with a slow sender IN_S ends while the
                                ; last data bit is still on the line, and a 0 there is no start bit
        SEND  1, R1             ; to the transmitter (stalls only if 2 bytes are already queued)
        JMP   rx_lp

; ---- core 1: transmitter ----
        .org  0x80
        LDI   R6, 0x02
        LDI   R7, 0x09
        RATE  R6, R7
        OUT_I 1, 0x10           ; TX idles high
tx_lp:  RECV  R1, 0             ; wait for a byte from core 0
        OUT_I 0, 0x10           ; start bit
        DELAY 519
        OUT_S R1, TX, 8
        OUT_I 1, 0x10           ; stop bit
        DELAY 518
        JMP   tx_lp
