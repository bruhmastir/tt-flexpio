; 1-Wire master on uio0 (open drain: drive low or release; needs a 4.7 kOhm pull-up to 3.3 V).
; Resets the bus, checks the presence pulse, sends Read ROM (0x33) and reads the 8-byte ROM code
; (family, 48-bit serial, CRC8) of the single device on the bus, for example a DS18B20.
; Results in the data memory (read by the host with READ_DMEM):
;   ROM (0x100-0x107) = the ROM bytes, PRES (0x108) = presence (0 = a device answered, 1 = none:
;   the program then stops without reading).
;
; Standard speed slots: reset 480 us low, presence sampled 70 us after release;
; write 1 = 6 us low then 64 us released, write 0 = 60 us low then 10 us released;
; read = 6 us low, release, sample 9 us later, 55 us to the end of the slot. Bits go LSB first.
; v3: one 16-bit count for each wait (480 us in one call), BRBIT/BR/DJNZ instead of LDI + JMPA.
;
; Registers: R1 byte, R2 bits left, R3 microseconds for `us`, R5 byte index, R6 scratch.

        .equ  BUS, 0x01
        .equ  US_PAD, 58            ; clock in MHz - 2: one `us` loop = 1 us (58 at 60 MHz)
        .equ  ROM, 0x100
        .equ  PRES, 0x108

        PINOWN R6, UIO, CLAIM, BUS
start:  OUT_I 0, BUS, Z             ; release the bus
        LDI   R3, 200
        CALL  us
        OUT_I 0, BUS                ; reset pulse: 480 us low
        LDI   R3, 480
        CALL  us
        OUT_I 0, 0, Z               ; release
        LDI   R3, 70
        CALL  us
        IN_P  R6, UIO, BUS          ; presence: the device holds the bus low
        LDI   R3, 410
        CALL  us                    ; 480 us after the release
        STORE R6, [PRES]            ; presence flag
        BR    NE, R6, 0, park       ; no device: stop
        LDI   R1, 0x33              ; Read ROM
        CALL  wbyte
        LDI   R5, 0
next:   CALL  rbyte
        STORE R1, [ROM + R5]+
        BR    LT, R5, 8, next
park:   JMP   park

; ---- write R1, LSB first ----
wbyte:  LDI   R2, 8
wbit:   OUT_I 0, BUS                ; slot starts: low
        BRBIT R1, 0, 1, w1
        LDI   R3, 60                ; write 0: 60 us low
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 10
        CALL  us
        JMP   wnext
w1:     LDI   R3, 6                 ; write 1: 6 us low
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 64
        CALL  us
wnext:  SHR   R1, R1, 1
        DJNZ  R2, wbit
        RET

; ---- read a byte into R1, LSB first ----
rbyte:  LDI   R2, 8
rbit:   OUT_I 0, BUS                ; slot starts: 6 us low
        LDI   R3, 6
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 9
        CALL  us
        IN_P  R6, UIO, BUS          ; sample 15 us into the slot
        SHR   R1, R1, 1
        BR    EQ, R6, 0, r0
        OR    R1, R1, 0x80
r0:     LDI   R3, 55
        CALL  us
        DJNZ  R2, rbit
        RET

; ---- wait R3 microseconds (60 cycles each at 60 MHz); R3 = 0 on return ----
us:     DELAY US_PAD
        DJNZ  R3, us                ; US_PAD + 2 = 1 us
        RET
