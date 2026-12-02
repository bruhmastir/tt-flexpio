; FlexPIO example: SPI mode 0 master, 3-wire (half-duplex: one bidirectional data line).
; Sends a command byte, then reads two reply bytes, like reading an ID from a sensor or flash.
; Assemble:  python3 assembler.py spi_read.asm spi_read.hex
;
; Pins: 0 = SIO (data, both directions), 1 = SCK (driven by the serial unit, data pin + 1), 2 = CS (active low)
; SCK = 60 MHz / 8 = 7.5 MHz. IN_S needs N >= 6 because the input path lags the pad by 2 cycles.
;
; Why 3-wire: the serial unit always puts the clock on (data pin + 1). OUT_S on pin 0 clocks pin 1,
; so IN_S must also use pin 0 for the clock to stay on pin 1. A separate MISO pin would get its own clock pin.
;
; Turnaround: after the command, OUT_P ... Z releases SIO (it drives only SCK and CS, low) so the
; slave can drive the line. The slave starts driving on the falling SCK edge at the end of the command,
; so there is about 1 cycle of overlap on real hardware; a series resistor on SIO is advisable.

.equ SIO, 0
.equ CS,  2

        LDI   R6, 0x00          ; N = 8 clocks per bit
        LDI   R7, 0x08
        RATE  R6, R7
        OUT_I 1, 0x04           ; CS high (idle)
        OUT_I 0, 0x03           ; SIO and SCK driven low
        LDI   R1, 0x9F          ; command byte
        LDI   R4, 0x06          ; mask: SCK and CS
        LDI   R5, 0x00

        OUT_I 0, 0x04           ; CS low: start of transaction
        OUT_S R1, SIO, 8, MSB, CLK
        OUT_P R5, R4, Z         ; SCK, CS stay low; SIO released (slave drives it now)
        IN_S  R2, SIO, 8, MSB, CLK
        IN_S  R3, SIO, 8, MSB, CLK
        OUT_I 1, 0x04           ; CS high: end of transaction
        OUT_I 0, 0x01           ; master drives SIO again
park:   JMP   park
