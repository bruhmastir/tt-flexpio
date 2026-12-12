; FlexPIO example: SPI mode 0 master, 3-wire (half-duplex: one bidirectional data line).
; Sends a command byte, then reads two reply bytes, like reading an ID from a sensor or flash.
; Assemble:  python3 assembler.py spi_read.asm spi_read.hex
;
; Pins: 0 = SIO out, 1 = SCK, 2 = SIO in, 3 = CS (active low). On the board, pins 0 and 2 are both
; wired to the device's single SIO line. OUT_S clocks data pin + 1 and IN_S clocks data pin - 1,
; so sending on pin 0 and receiving on pin 2 share SCK on pin 1 (same as spi_4wire.asm).
; SCK = 60 MHz / 8 = 7.5 MHz. IN_S needs N >= 6 because the input path lags the pad by 2 cycles.
;
; Turnaround: after the command, OUT_P ... Z releases SIO (it drives only SCK and CS, low) so the
; slave can drive the line. The slave starts driving on the falling SCK edge at the end of the command,
; so there is about 1 cycle of overlap on real hardware; a series resistor on SIO is advisable.

.equ SIO_OUT, 0
.equ SIO_IN,  2

        PINOWN R6, UIO, CLAIM, 0x0F   ; v3: claim the four SPI pins (all pins are free after reset)
        RATE  8                 ; N = 8 clocks per bit
        OUT_I 1, 0x08           ; CS high (idle)
        OUT_I 0, 0x03           ; SIO out and SCK driven low; pin 2 stays an input
        LDI   R1, 0x9F          ; command byte
        LDI   R4, 0x0A          ; mask: SCK and CS
        LDI   R5, 0x00

        OUT_I 0, 0x08           ; CS low: start of transaction
        OUT_S R1, SIO_OUT, 8, MSB, CLK
        OUT_P R5, R4, Z         ; SCK, CS stay low; SIO released (slave drives it now)
        IN_S  R2, SIO_IN, 8, MSB, CLK
        IN_S  R3, SIO_IN, 8, MSB, CLK
        OUT_I 1, 0x08           ; CS high: end of transaction
        OUT_I 0, 0x01           ; master drives SIO again
park:   JMP   park
