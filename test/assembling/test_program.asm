; FlexPIO example: UART transmit, 115200 baud 8N1 at 60 MHz, sends 'H' (0x48) forever on pin 0.
; Assemble:  python3 assembler.py test_program.asm test_program.hex
; Run by test_uart_tx (test/test.py), which checks every edge of the frame.

.equ TX, 0

        PINOWN R6, UIO, CLAIM, 0x01   ; v3: claim the pin it drives (all pins are free after reset)
        RATE  521               ; N = 521 clocks per bit (60 MHz / 115200)
        OUT_I 1, 0x01           ; TX idles high
        LDI   R1, 0x48          ; 'H'

loop:   OUT_I 0, 0x01           ; start bit: OUT_I (1) + DELAY (519) + OUT_S setup (1) = 521 cycles
        DELAY 519
        OUT_S R1, TX, 8         ; 8 data bits, LSB first, 521 cycles each
        OUT_I 1, 0x01           ; stop bit
        DELAY 518               ; OUT_I (1) + DELAY (518) + JMP (2: every jump takes 2 cycles) = 521 cycles
        JMP   loop
