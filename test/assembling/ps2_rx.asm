; FlexPIO example: PS/2 host, receiving from a keyboard or mouse.
; The device drives the clock (10-16.7 kHz) and the data line, both open-drain with pull-ups;
; the host only listens, so the program owns no pins and drives nothing. Each frame: start bit (0),
; 8 data bits LSB first, odd parity, stop bit (1); the host reads DATA when CLK falls.
; v3: every frame is stored as a 16-bit word in the data memory from FRAMES on, and the word
; count in NFRAMES, so the host reads the key codes with READ_DMEM while the core keeps running:
;   low byte = the data byte, high byte = errors: bit 0 start bit not 0, bit 1 parity wrong,
;   bit 2 stop bit not 1.
; WAIT does all the timing, so any clock rate works. Run by test_ps2_rx (test/test.py).
;
; Pins: uio0 = DATA, uio1 = CLK.
; R1 bit mask  R2 byte  R3 parity  R4 frame count  R5 errors  R7 scratch

        .equ  NFRAMES, 0x100        ; word: frames received
        .equ  FRAMES,  0x102        ; words

        LDI   R4, 0
frame:  WAIT  UIO, 0x00, 0x02       ; start bit: CLK low
        IN_P  R5, UIO, 0x01         ; errors bit 0 = start bit was 1
        WAIT  UIO, 0x02, 0x02       ; CLK high
        LDI   R1, 1
        LDI   R2, 0
        LDI   R3, 0
bitl:   WAIT  UIO, 0x00, 0x02
        IN_P  R7, UIO, 0x01         ; 0 or 1
        XOR   R3, R3, R7            ; parity
        SUB   R7, R0, R7            ; 0x0000 or 0xFFFF
        AND   R7, R7, R1
        OR    R2, R2, R7            ; set the bit, no branch
        WAIT  UIO, 0x02, 0x02
        ADD   R1, R1, R1
        BRBIT R1, 8, 0, bitl        ; until the mask reaches bit 8: 8 bits read
        WAIT  UIO, 0x00, 0x02       ; parity bit
        IN_P  R7, UIO, 0x01
        XOR   R3, R3, R7            ; odd parity: the 9 bits XOR to 1
        WAIT  UIO, 0x02, 0x02
        BR    NE, R3, 0, p_ok
        OR    R5, R5, 0x02
p_ok:   WAIT  UIO, 0x00, 0x02       ; stop bit
        IN_P  R7, UIO, 0x01
        XOR   R7, R7, 1             ; 1 if the stop bit was 0
        SHL   R7, R7, 2
        OR    R5, R5, R7
        WAIT  UIO, 0x02, 0x02
        SWAP  R5, R5                ; errors to the high byte
        OR    R5, R5, R2
        SHL   R7, R4, 1             ; word address = FRAMES + 2 * count
        STORE.W R5, [FRAMES + R7]
        ADD   R4, R4, 1
        STORE.W R4, [NFRAMES]
        JMP   frame
