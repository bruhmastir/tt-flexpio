; FlexPIO example: PS/2 host, receiving from a keyboard or mouse.
; The device drives the clock (10-16.7 kHz) and the data line, both open-drain with pull-ups;
; the host only listens, so both pins stay released. Each frame: start bit (0), 8 data bits
; LSB first, odd parity, stop bit (1); the host reads DATA when CLK falls.
; Every frame is stored as a word in memory from address 0xF0 on (STORE used as data RAM):
;   low byte = the data byte, high byte = errors: bit 0 start bit not 0, bit 1 parity wrong,
;   bit 2 stop bit not 1. The host reads them back through the loader.
; WAIT does all the timing, so any clock rate works. Run by test_ps2_rx (test/test.py).
;
; Pins: 0 = DATA, 1 = CLK.
; R1 bit mask  R2 byte  R3 parity  R4 store address  R5 errors  R6 = 0x02 (CLK mask)  R7 scratch

        OUT_I 0, 0x00, Z        ; release every pin
        LDI   R6, 0x02
        LDI   R4, 0xF0

frame:  WAIT  R0, R6            ; start bit: CLK low
        LDI   R5, 1
        IN_P  R5, R5            ; errors bit 0 = start bit was 1
        WAIT  R6, R6            ; CLK high
        LDI   R1, 1
        LDI   R2, 0
        LDI   R3, 0
bitl:   WAIT  R0, R6
        LDI   R7, 1
        IN_P  R7, R7            ; 0 or 1
        XOR   R3, R3, R7        ; parity
        SUB   R7, R0, R7        ; 0x00 or 0xFF
        AND   R7, R7, R1
        OR    R2, R2, R7        ; set the bit, no branch
        WAIT  R6, R6
        ADD   R1, R1, R1
        LDI   R7, bitl
        JMPA  R7, R1, NEZ

        WAIT  R0, R6            ; parity bit
        LDI   R7, 1
        IN_P  R7, R7
        XOR   R3, R3, R7        ; odd parity: the 9 bits XOR to 1
        WAIT  R6, R6
        LDI   R7, p_ok
        JMPA  R7, R3, NEZ
        LDI   R7, 0x02
        OR    R5, R5, R7
p_ok:   WAIT  R0, R6            ; stop bit
        LDI   R7, 1
        IN_P  R7, R7
        SUB   R7, R0, R7        ; 0xFF if 1
        NOT   R7, R7            ; 0xFF if 0
        LDI   R1, 0x04
        AND   R7, R7, R1
        OR    R5, R5, R7
        WAIT  R6, R6
        STORE R4, R5, R2
        LDI   R7, 1
        ADD   R4, R4, R7
        JMP   frame
