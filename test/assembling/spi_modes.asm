; FlexPIO example: SPI master in firmware, any mode 0-3, full duplex (sends and receives at once).
; v3: the serial unit now does modes 0-3 in hardware (OUT_S/IN_S flags CPOL, CPHA), but one
; transfer either sends or receives. This firmware version is kept because it does both at once
; (full duplex); it bit-bangs the clock, so the polarity (CPOL) and phase (CPHA) are free. Set them with the two .equ lines:
;   mode 0: IDLE 0, PHASE 0     mode 1: IDLE 0, PHASE 1
;   mode 2: IDLE 2, PHASE 0     mode 3: IDLE 2, PHASE 1      (IDLE is the SCK level as pin 1's bit)
; PHASE 0: MOSI is set before the leading clock edge, both sides sample on the leading edge.
; PHASE 1: MOSI changes on the leading edge, both sides sample on the trailing edge.
; Sends R1 = 0xA5 MSB first, receives one byte into R2. About 1.8 MHz SCK at 60 MHz.
; Run by test_spi_modes (test/test.py) in all four modes.
;
; Pins: 0 = MOSI, 1 = SCK, 2 = MISO, 3 = CS (active low).
; R1 byte out  R2 byte in  R3 bits left  R4 SCK level of the leading edge  R6 = 0x02 (SCK mask)
; R5 R7 scratch / jump targets

.equ IDLE, 0
.equ PHASE, 0

        PINOWN R5, UIO, CLAIM, 0x0B ; v3: MOSI, SCK, CS (MISO is only read)
        LDI   R6, 0x02
        LDI   R5, IDLE
        XOR   R4, R5, R6        ; leading-edge level = the opposite of idle
        OUT_P R5, R6            ; SCK at its idle level
        OUT_I 1, 0x08           ; CS high
        OUT_I 0, 0x01           ; MOSI low
        LDI   R1, 0xA5
        LDI   R2, 0
        LDI   R3, 8
        OUT_I 0, 0x08           ; CS low: start
        LDI   R5, PHASE
        BR    NE, R5, 0, ph1
        CALL  xfer0
        JMP   fin
ph1:    CALL  xfer1
fin:    DELAY 4
        OUT_I 1, 0x08           ; CS high: end
park:   JMP   park

; ---- PHASE 0: set MOSI, leading edge, sample, trailing edge ----
xfer0:  CALL  mosi
        OUT_P R4, R6            ; leading edge
        CALL  sample
        XOR   R5, R4, R6
        OUT_P R5, R6            ; trailing edge
        DJNZ  R3, xfer0
        RET

; ---- PHASE 1: leading edge, set MOSI, trailing edge, sample ----
xfer1:  OUT_P R4, R6            ; leading edge
        CALL  mosi
        XOR   R5, R4, R6
        OUT_P R5, R6            ; trailing edge
        CALL  sample
        DJNZ  R3, xfer1
        RET

; MOSI = bit 7 of R1, then R1 <<= 1
mosi:   BRBIT R1, 7, 1, m1
        OUT_I 0, 0x01
        JMP   md
m1:     OUT_I 1, 0x01
md:     ADD   R1, R1, R1
        RET

; R2 = R2 << 1 | MISO
sample: IN_P  R5, UIO, 0x04
        ADD   R2, R2, R2
        BR    EQ, R5, 0, s0
        OR    R2, R2, 1
s0:     RET
