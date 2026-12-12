; NEC infrared remote decoder on uio0 (output of an IR receiver module such as a TSOP38238: idle
; high, low while the 38 kHz carrier is on). Decodes every frame, checks it, and keeps the last one
; in the data memory, where the host reads it with READ_DMEM while the core runs:
;     RES  (word 0x100) = {errors, command}  errors bit 0: address check failed, 1: command check failed
;     ADDR (word 0x102) = address            NFR (word 0x104) = frames decoded
;     RAW  (0x108-0x10B) = the 4 raw bytes
; Repeat codes (key held) and noise are ignored. The program owns no pin: it only listens.
;
; NEC: 9 ms mark, 4.5 ms space, 32 bits LSB first (address, ~address, command, ~command), stop mark.
; Every bit is a 562 us mark, then a 562 us space (0) or 1687 us (1). The program waits for the end
; of each mark and samples the line 850 us later: still high = 1.
; v3: immediate WAITs and IN_P masks, BR/DJNZ instead of LDI + JMPA, one 16-bit count for 5 ms.
;
; Registers: R1 byte, R2 bits left, R3 count for `t10`, R5 byte index, R6 scratch.

        .equ  T10_PAD, 598          ; cycles per 10 us - 2 (598 at 60 MHz): DELAY + DJNZ = 10 us
        .equ  RES,  0x100
        .equ  ADDR, 0x102
        .equ  NFR,  0x104
        .equ  RAW,  0x108

        STORE.W R0, [NFR]           ; no frames yet
frame:  WAIT  UIO, 0x00, 0x01       ; a mark starts
        LDI   R3, 500
        CALL  t10                   ; 5 ms later
        IN_P  R6, UIO, 0x01
        BR    NE, R6, 0, frame      ; already high: not a 9 ms leader
        WAIT  UIO, 0x01, 0x01       ; the space starts
        LDI   R3, 250
        CALL  t10                   ; 2.5 ms later
        IN_P  R6, UIO, 0x01
        BR    EQ, R6, 0, frame      ; low: a repeat code (2.25 ms space, then its mark): ignore
        WAIT  UIO, 0x00, 0x01       ; first bit's mark
        LDI   R5, 0
byte:   LDI   R2, 8
        LDI   R1, 0
bit:    WAIT  UIO, 0x01, 0x01       ; mark ends
        LDI   R3, 85
        CALL  t10                   ; 850 us into the space
        IN_P  R6, UIO, 0x01
        SHR   R1, R1, 1
        BR    EQ, R6, 0, b0         ; low: the next mark has begun, bit 0
        OR    R1, R1, 0x80
        WAIT  UIO, 0x00, 0x01       ; bit 1: wait for the next mark
b0:     DJNZ  R2, bit
        STORE R1, [RAW + R5]+
        BR    LT, R5, 4, byte

        LOAD  R1, [RAW]             ; address; check byte 1 = ~byte 0, byte 3 = ~byte 2
        LOAD  R2, [RAW + 1]
        XOR   R2, R1, R2
        XOR   R2, R2, 0xFF          ; 0 if they match
        LDI   R3, 0
        BR    EQ, R2, 0, aok
        LDI   R3, 0x100
aok:    LOAD  R2, [RAW + 2]         ; command
        LOAD  R6, [RAW + 3]
        XOR   R6, R2, R6
        XOR   R6, R6, 0xFF
        BR    EQ, R6, 0, cok
        OR    R3, R3, 0x200
cok:    OR    R3, R3, R2
        STORE.W R3, [RES]
        STORE.W R1, [ADDR]
        LOAD.W R6, [NFR]
        ADD   R6, R6, 1
        STORE.W R6, [NFR]
        JMP   frame

; ---- wait R3 x 10 us ----
t10:    DELAY T10_PAD
        DJNZ  R3, t10               ; T10_PAD + 2 = 10 us
        RET
