; FlexPIO example: full-duplex UART bridge, core 1 (page 1): the transmitter.
; See uart_full_duplex_rx.asm for the description and core 0's receiver.

.equ TX, 4

; ---- core 1: transmitter ----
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
