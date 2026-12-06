; NEC infrared remote decoder on pin 0 (output of an IR receiver module such as a TSOP38238:
; idle high, low while the 38 kHz carrier is on). Decodes every frame, checks it, and keeps the
; last one in the data page:
;     0xF0 = {errors, command}   errors bit 0: address check failed, bit 1: command check failed
;     0xF1 = {0, address}        0xF2 = {0, frames decoded}      0xF4-0xF7 = the 4 raw bytes
; Repeat codes (key held) and noise are ignored.
;
; NEC: 9 ms mark, 4.5 ms space, 32 bits LSB first (address, ~address, command, ~command), stop mark.
; Every bit is a 562 us mark, then a 562 us space (0) or 1687 us (1). The program waits for the end
; of each mark and samples the line 850 us later: still high = 1.
;
; Registers: R1 byte, R2 bits left, R3 count for `t10`, R4 = 1 (pin mask), R5 address,
;            R6 R7 scratch.

        .equ  T10_PAD, 596          ; cycles per 10 us - 4 (596 at 60 MHz)

start:  LDI   R4, 1
        LDI   R5, 0xF2
        STORE R5, R0, R0            ; no frames yet
frame:  WAIT  R0, R4                ; a mark starts
        LDI   R3, 250
        CALL  t10
        LDI   R3, 250
        CALL  t10                   ; 5 ms later
        IN_P  R6, R4
        LDI   R7, frame
        JMPA  R7, R6, NEZ           ; already high: not a 9 ms leader
        WAIT  R4, R4                ; the space starts
        LDI   R3, 250
        CALL  t10                   ; 2.5 ms later
        IN_P  R6, R4
        LDI   R7, frame
        JMPA  R7, R6, EQZ           ; low: a repeat code (2.25 ms space, then its 562 us mark), ignore
        WAIT  R0, R4                ; first bit's mark
        LDI   R5, 0xF4
byte:   LDI   R2, 8
        LDI   R1, 0
bit:    WAIT  R4, R4                ; mark ends
        LDI   R3, 85
        CALL  t10                   ; 850 us into the space
        IN_P  R6, R4
        SHR   R1, R1
        LDI   R7, b0
        JMPA  R7, R6, EQZ           ; low: the next mark has begun, bit 0
        LDI   R6, 0x80
        OR    R1, R1, R6
        WAIT  R0, R4                ; bit 1: wait for the next mark
b0:     SUB   R2, R2, R4
        LDI   R7, bit
        JMPA  R7, R2, NEZ
        STORE R5, R0, R1
        ADD   R5, R5, R4
        LDI   R6, 0xF8
        LDI   R7, byte
        JMPB  R7, R5, R6, LT

        LDI   R5, 0xF4              ; check: byte 1 = ~byte 0, byte 3 = ~byte 2
        LOAD  R1, R5, L             ; address
        ADD   R5, R5, R4
        LOAD  R2, R5, L
        XOR   R2, R1, R2
        NOT   R2, R2                ; 0 if they match
        LDI   R3, 0
        LDI   R7, aok
        JMPA  R7, R2, EQZ
        LDI   R3, 1
aok:    ADD   R5, R5, R4
        LOAD  R2, R5, L             ; command
        ADD   R5, R5, R4
        LOAD  R6, R5, L
        XOR   R6, R2, R6
        NOT   R6, R6
        LDI   R7, cok
        JMPA  R7, R6, EQZ
        LDI   R6, 2
        OR    R3, R3, R6
cok:    LDI   R5, 0xF0
        STORE R5, R3, R2
        ADD   R5, R5, R4
        STORE R5, R0, R1
        ADD   R5, R5, R4
        LOAD  R6, R5, L             ; frames + 1
        ADD   R6, R6, R4
        STORE R5, R0, R6
        JMP   frame

; ---- wait R3 x 10 us ----
t10:    DELAY T10_PAD
        LDI   R7, t10
        SUB   R3, R3, R4
        JMPA  R7, R3, NEZ           ; T10_PAD + 1 + 1 + 2 = 10 us
        RET
