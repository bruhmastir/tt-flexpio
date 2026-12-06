; WS2812 / NeoPixel LED strip driver, 800 kHz, on pin 0 (DIN of the first LED).
; Sends the GRB bytes in `pixels` (two per word, high byte first), then holds the line low for
; the reset (> 50 us), and repeats. Shows LOAD: the colours are a table, not code.
;
; At 60 MHz one bit is 75 cycles (1.25 us): a 0 is 24 cycles high (0.4 us) then 51 low,
; a 1 is 48 high (0.8 us) then 27 low. Every path below is counted from the OUT_I 1 at t = 0;
; jumps are always 2 cycles, LOAD 3.
;
; Registers: R2 byte being sent (shifted left), R3 bits left in it, R4 byte index,
;            R5 = address of `one`, R6 R7 scratch.

        .equ  COUNT, 9              ; bytes in the frame (3 LEDs x GRB)

start:  OUT_I 0, 0x01               ; line low
        LDI   R5, one
        LDI   R4, 0
        LDI   R6, pixels
        LOAD  R2, R6, H             ; byte 0
        LDI   R3, 8
        JMP   bit

bit:    OUT_I 1, 0x01               ; t = 0: high from t = 1
        JMPA  R5, R2, BIT1 7        ; 3
        DELAY 21                    ; 24
        OUT_I 0, 0x01               ; 25: low after 24 cycles high
        DELAY 24                    ; 49
        JMP   common                ; 51
one:    DELAY 45                    ; 48
        OUT_I 0, 0x01               ; 49: low after 48 cycles high
        DELAY 2                     ; 51
common: ADD   R2, R2, R2            ; 52: next bit to bit 7
        LDI   R6, 1                 ; 53
        SUB   R3, R3, R6            ; 54
        LDI   R7, newbyte           ; 55
        JMPA  R7, R3, EQZ           ; 57
        DELAY 16                    ; 73
        JMP   bit                   ; 75

newbyte: LDI  R3, 8                 ; 58
        ADD   R4, R4, R6            ; 59: next byte index
        LDI   R7, COUNT             ; 60
        LDI   R6, done              ; 61
        JMPB  R6, R4, R7, EQ        ; 63: all sent
        SHR   R6, R4                ; 64: word = index / 2
        LDI   R7, pixels            ; 65
        ADD   R6, R6, R7            ; 66
        LDI   R7, odd               ; 67
        JMPA  R7, R4, BIT1 0        ; 69: odd index: low byte
        LOAD  R2, R6, H             ; 72
        DELAY 1                     ; 73
        JMP   bit                   ; 75
odd:    LOAD  R2, R6, L             ; 72
        DELAY 1                     ; 73
        JMP   bit                   ; 75

done:   DELAY 2048                  ; reset: line low for > 50 us (3000 cycles)
        DELAY 1500
        JMP   start

pixels: .word 0xFF00, 0x8012, 0x3456, 0xA55A, 0x0F00   ; GRB: FF 00 80 | 12 34 56 | A5 5A 0F
