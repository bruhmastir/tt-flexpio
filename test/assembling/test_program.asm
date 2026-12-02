; FlexPIO example: UART transmit, 115200 baud 8N1 at 60 MHz, sends 'H' (0x48) forever on pin 0.
; Assemble:  python3 assembler.py test_program.asm test_program.hex
; (Not yet run on the chip or in a test; the timing comments show the intent.)

.equ TX, 0

        LDI   R6, 0x02          ; N = 0x0209 = 521 clocks per bit (60 MHz / 115200)
        LDI   R7, 0x09
        RATE  R6, R7
        OUT_I 1, 0x01           ; TX idles high
        LDI   R1, 0x48          ; 'H'

loop:   OUT_I 0, 0x01           ; start bit: OUT_I (1) + DELAY (519) + OUT_S setup (1) = 521 cycles
        DELAY 519
        OUT_S R1, TX, 8         ; 8 data bits, LSB first, 521 cycles each
        OUT_I 1, 0x01           ; stop bit
        DELAY 519               ; + OUT_I + JMP = 521 cycles
        JMP   loop
