; FlexPIO example: SWD (Serial Wire Debug) host: reads the debug port ID register (DPIDR) of an
; Arm target. Bit-banged, LSB first:
;   line reset (56 cycles with SWDIO high), 8 idle cycles,
;   request 0xA5 (start, DP, read, address 0, parity, stop, park),
;   turnaround (the host releases SWDIO), 3-bit ACK, 32 data bits, parity, turnaround back,
;   8 idle cycles.
; The host sets SWDIO while SWCLK is low; the target samples it on the rising edge. In the read
; phase the target changes SWDIO after a rising edge and the host samples it before the next one.
; Results: R4 = ACK in bits 7:5 (OK = 0x20), R3 = parity check (0 = good), and the 32-bit value
; is stored in the data memory: LO (word 0x100) = bits 15:0, HI (word 0x102) = bits 31:16.
; v3 port: BR/BRBIT/DJNZ replace LDI + JMPA; loops end when the bit mask reaches bit 8 (registers
; are 16 bits, so the mask no longer overflows to 0 after bit 7).
; Run by test_swd_read (test/test.py).
;
; Pins: 0 = SWDIO, 1 = SWCLK.
; R1 byte / bit mask  R2 bit mask / byte in  R3 parity  R4 R5 results  R6 scratch

.equ LO, 0x100
.equ HI, 0x102

        PINOWN R1, UIO, CLAIM, 0x03   ; v3: claim SWDIO and SWCLK
        OUT_I 1, 0x03           ; SWDIO and SWCLK high
        LDI   R4, 7
reset:  LDI   R1, 0xFF          ; 7 x 8 = 56 ones: line reset
        CALL  wbyte
        DJNZ  R4, reset
        LDI   R1, 0x00          ; idle
        CALL  wbyte
        LDI   R1, 0xA5          ; request: read DPIDR
        CALL  wbyte
        OUT_I 0, 0x02, Z        ; turnaround: SWCLK low, SWDIO released
        DELAY 4
        OUT_I 1, 0x02
        DELAY 4
        LDI   R1, 0x20          ; ACK: 3 bits into R2 bits 7:5
        CALL  rbits
        MOV   R4, R2
        LDI   R3, 0
        CALL  rbyte
        MOV   R5, R2
        CALL  rbyte
        SHL   R2, R2, 8
        OR    R2, R2, R5
        STORE.W R2, [LO]        ; bits 15:0
        CALL  rbyte
        MOV   R5, R2
        CALL  rbyte
        SHL   R2, R2, 8
        OR    R2, R2, R5
        STORE.W R2, [HI]        ; bits 31:16
        LDI   R1, 0x80          ; parity bit: R3 = 0 if good
        CALL  rbits
        OUT_I 0, 0x02           ; turnaround back
        DELAY 4
        OUT_I 1, 0x02
        DELAY 4
        OUT_I 0, 0x03           ; drive SWDIO again (0), SWCLK low
        LDI   R1, 0x00          ; idle
        CALL  wbyte
park:   JMP   park

; send R1, LSB first
wbyte:  LDI   R2, 1
wb:     AND   R6, R1, R2
        BR    NE, R6, 0, w1
        OUT_I 0, 0x03           ; SWCLK low, SWDIO 0
        JMP   wc
w1:     OUT_I 0, 0x02           ; SWCLK low
        OUT_I 1, 0x01           ; SWDIO 1
wc:     DELAY 4
        OUT_I 1, 0x02           ; SWCLK high: the target samples
        DELAY 4
        ADD   R2, R2, R2
        BRBIT R2, 8, 0, wb      ; 16-bit registers: stop when the mask reaches bit 8
        RET

; read 8 bits into R2 (rbyte), or from bit mask R1 up to bit 7 (rbits); parity into R3
rbyte:  LDI   R1, 1
rbits:  LDI   R2, 0
rb:     OUT_I 0, 0x02           ; SWCLK low
        DELAY 4
        IN_P  R6, UIO, 0x01
        XOR   R3, R3, R6
        BR    EQ, R6, 0, r0
        OR    R2, R2, R1
r0:     OUT_I 1, 0x02           ; SWCLK high: the target moves to the next bit
        DELAY 4
        ADD   R1, R1, R1
        BRBIT R1, 8, 0, rb
        RET
