; FlexPIO example: 10BASE-T transmit (one core, core 0). TD+ on uio0, TD- on uio1 (to the line
; through the usual isolation transformer and resistors).
; Manchester at 6 clocks per bit = 10 Mbit/s at 60 MHz (SERMODE MANCH; DIFF puts the complement
; of TD+ on TD-), every byte chained to the next with no gap, and the FCS (CRC-32) from the CRC
; unit. A frame ends with TP_IDL (TD+ high for 300 ns, then idle).
;
; Data memory:
;   0x000  GO (word): the host writes the frame length in bytes (destination address to the end of
;          the payload, 60-1514); the core sends preamble, SFD, the frame and its FCS, then writes 0
;   0x002  link pulse period (word) in units of 1000 clocks (960 = 16 ms at 60 MHz)
;   0x004  frames sent (word)
;   0x010  the frame: destination, source, type/length, payload (padded to 60 bytes by the host)
; Between frames: a normal link pulse (TD+ high for 100 ns) every period; otherwise both lines low.
;
; R1 period count, R2 bytes left, R3 frame pointer, R4-R7 scratch, R12-R13 CRC configuration

        .equ  GO,    0x000
        .equ  NLPI,  0x002
        .equ  NSENT, 0x004
        .equ  FRAME, 0x010

        LDI   R12, 0xEDB8           ; CRC-32: reflected 0x04C11DB7 = 0xEDB88320, start 0xFFFFFFFF
        LDI   R13, 0x8320
        CRCCFG R12, R13, POLY
        LDI   R12, 0xFFFF
        LDI   R13, 0xFFFF
        CRCCFG R12, R13, INIT
        PINOWN R5, UIO, CLAIM, 0x03 ; TD+ and TD-
        OUT_I UIO, 0, 0x03          ; idle: both low
        RATE  6
        SERMODE MANCH, DIFF, CHAIN
        STORE.W R0, [NSENT]

nlp:    OUT_I UIO, 0x01, 0x03       ; link pulse: TD+ high, TD- low for 6 clocks (100 ns)
        DELAY 5
        OUT_I UIO, 0, 0x03
        LOAD.W R1, [NLPI]
idle:   LOAD.W R2, [GO]             ; 1000 clocks per pass
        BR    NE, R2, 0, send
        DELAY 994
        DJNZ  R1, idle
        JMP   nlp

send:   CRCRD R0, L, CLR
        LDI   R4, 0x55
        LDI   R6, 7
pre:    OUT_S R4, 0, 8, PAIR 1      ; preamble: 7 x 0x55, sent LSB first: 1010...
        DJNZ  R6, pre
        LDI   R4, 0xD5
        OUT_S R4, 0, 8, PAIR 1      ; start frame delimiter
        LDI   R3, FRAME
byte:   LOAD  R5, [R3]+
        CRC   R5, 8, LSB
        OUT_S R5, 0, 8, PAIR 1
        DJNZ  R2, byte
        CRCRD R6, L                 ; FCS: the complement of the CRC, low byte first
        CRCRD R7, H
        NOT   R6, R6
        NOT   R7, R7
        OUT_S R6, 0, 8, PAIR 1
        SWAP  R6, R6
        OUT_S R6, 0, 8, PAIR 1
        OUT_S R7, 0, 8, PAIR 1
        SWAP  R7, R7
        OUT_S R7, 0, 8, PAIR 1      ; taken when the byte before it starts: 2 bytes still to go
        OUT_I UIO, 0x01, 0x03       ; TP_IDL: TD+ high as soon as the serial unit lets go
        DELAY 112                   ; the last 2 bytes (96 clocks), then 300 ns of TP_IDL
        OUT_I UIO, 0, 0x03          ; idle
        STORE.W R0, [GO]
        LOAD.W R5, [NSENT]
        ADD   R5, R5, 1
        STORE.W R5, [NSENT]
        JMP   nlp
