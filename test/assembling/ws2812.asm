; WS2812 / NeoPixel LED strip driver, 800 kHz, on uio0 (DIN of the first LED).
; v3: the colours live in the data memory, where the host writes them (WRITE_DMEM) while the core
; runs: the core sends the frame, holds the reset, re-reads COUNT and the bytes, and repeats. So the
; host changes the LEDs without ever stopping or reloading the program.
;
; Data memory:  COUNT (word at 0x000) = bytes per frame (3 per LED, GRB order; 0 = send nothing)
;               PIX   (0x002 ...)     = the bytes
;
; At 60 MHz one bit is 75 cycles (1.25 us): a 0 is 24 cycles high (0.4 us) then 51 low, a 1 is
; 48 high (0.8 us) then 27 low. Every path is counted from the OUT_I 1 at t = 0; every control
; instruction takes 2 cycles, LOAD 2.
;
; Registers: R2 byte being sent (shifted left), R3 bits left in it, R4 address of the next byte,
;            R5 bytes left.

        .equ  COUNT, 0x000
        .equ  PIX,   0x002

        PINOWN R1, UIO, CLAIM, 0x01
start:  OUT_I 0, 0x01               ; line low
        LOAD.W R5, [COUNT]
        BR    EQ, R5, 0, reset      ; nothing to send
        LDI   R4, PIX
        LOAD  R2, [R4]+             ; byte 0
        LDI   R3, 8

bit:    OUT_I 1, 0x01               ; t = 0: high from t = 1
        BRBIT R2, 7, 1, one         ; 3
        DELAY 21                    ; 24
        OUT_I 0, 0x01               ; 25: low after 24 cycles high
        DELAY 24                    ; 49
        JMP   common                ; 51
one:    DELAY 45                    ; 48
        OUT_I 0, 0x01               ; 49: low after 48 cycles high
        DELAY 2                     ; 51
common: ADD   R2, R2, R2            ; 52: next bit to bit 7
        DJNZ  R3, nextbit           ; 54
        LDI   R3, 8                 ; 55: next byte
        LOAD  R2, [R4]+             ; 57
        DJNZ  R5, nextbyte          ; 59
reset:  DELAY 3600                  ; reset: line low for > 50 us
        JMP   start
nextbit: DELAY 19                   ; 73
        JMP   bit                   ; 75
nextbyte: DELAY 14                  ; 73
        JMP   bit                   ; 75
