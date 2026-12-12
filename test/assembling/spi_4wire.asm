; FlexPIO example: SPI mode 0 master, standard 4-wire (half duplex: send, then read).
; Sends a command byte on MOSI, then reads two reply bytes on MISO, like reading an ID from flash.
; Assemble:  python3 assembler.py spi_4wire.asm spi_4wire.hex
;
; Pins: 0 = MOSI, 1 = SCK, 2 = MISO, 3 = CS (active low).
; The serial unit puts the clock on data pin + 1 for OUT_S and data pin - 1 for IN_S,
; so OUT_S on pin 0 and IN_S on pin 2 both clock pin 1.
; SCK = 60 MHz / 8 = 7.5 MHz (IN_S needs N >= 6). MISO stays an input the whole time (never driven).

.equ MOSI, 0
.equ MISO, 2

        PINOWN R6, UIO, CLAIM, 0x0F   ; v3: claim the four SPI pins (all pins are free after reset)
        RATE  8                 ; N = 8 clocks per bit
        OUT_I 1, 0x08           ; CS high (idle)
        OUT_I 0, 0x03           ; MOSI and SCK driven low; MISO (pin 2) left as an input
        LDI   R1, 0x9F          ; command byte

        OUT_I 0, 0x08           ; CS low: start of transaction
        OUT_S R1, MOSI, 8, MSB, CLK
        IN_S  R2, MISO, 8, MSB, CLK
        IN_S  R3, MISO, 8, MSB, CLK
        OUT_I 1, 0x08           ; CS high: end of transaction
park:   JMP   park
