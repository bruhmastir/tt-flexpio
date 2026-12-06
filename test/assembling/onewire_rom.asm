; 1-Wire master on pin 0 (open drain: drive low or release; needs a 4.7 kOhm pull-up to 3.3 V).
; Resets the bus, checks the presence pulse, sends Read ROM (0x33) and reads the 8-byte ROM code
; (family, 48-bit serial, CRC8) of the single device on the bus, for example a DS18B20.
; Results, as {0, byte} words of the data page: 0xF0-0xF7 = ROM bytes, 0xF8 = presence
; (0 = a device answered, 1 = none: the program then stops without reading).
;
; Standard speed slots: reset 480 us low, presence sampled 70 us after release;
; write 1 = 6 us low then 64 us released, write 0 = 60 us low then 10 us released;
; read = 6 us low, release, sample 9 us later, 55 us to the end of the slot. Bits go LSB first.
;
; Registers: R1 byte, R2 bits left, R3 microseconds for `us`, R4 = 1, R5 store address,
;            R6 R7 scratch.

        .equ  BUS, 0x01
        .equ  US_PAD, 56            ; clock in MHz - 4: one `us` loop = 1 us (56 at 60 MHz)

start:  LDI   R4, 1
        OUT_I 0, BUS, Z             ; release the bus
        LDI   R3, 200
        CALL  us
        OUT_I 0, BUS                ; reset pulse: 480 us low
        LDI   R3, 240
        CALL  us
        LDI   R3, 240
        CALL  us
        OUT_I 0, 0, Z               ; release
        LDI   R3, 70
        CALL  us
        IN_P  R6, R4                ; presence: the device holds the bus low
        LDI   R3, 240
        CALL  us
        LDI   R3, 170
        CALL  us                    ; 480 us after the release
        LDI   R5, 0xF8
        STORE R5, R0, R6            ; presence flag
        LDI   R7, park
        JMPA  R7, R6, NEZ           ; no device: stop
        LDI   R1, 0x33              ; Read ROM
        CALL  wbyte
        LDI   R5, 0xF0
next:   CALL  rbyte
        STORE R5, R0, R1
        ADD   R5, R5, R4
        LDI   R6, 0xF8
        LDI   R7, next
        JMPB  R7, R5, R6, LT
park:   JMP   park

; ---- write R1, LSB first ----
wbyte:  LDI   R2, 8
wbit:   OUT_I 0, BUS                ; slot starts: low
        LDI   R7, w1
        JMPA  R7, R1, BIT1 0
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
wnext:  SHR   R1, R1
        SUB   R2, R2, R4
        LDI   R7, wbit
        JMPA  R7, R2, NEZ
        RET

; ---- read a byte into R1, LSB first ----
rbyte:  LDI   R2, 8
rbit:   OUT_I 0, BUS                ; slot starts: 6 us low
        LDI   R3, 6
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 9
        CALL  us
        IN_P  R6, R4                ; sample 15 us into the slot
        SHR   R1, R1
        LDI   R7, r0
        JMPA  R7, R6, EQZ
        LDI   R6, 0x80
        OR    R1, R1, R6
r0:     LDI   R3, 55
        CALL  us
        SUB   R2, R2, R4
        LDI   R7, rbit
        JMPA  R7, R2, NEZ
        RET

; ---- wait R3 microseconds (60 cycles each at 60 MHz); R3 = 0 on return ----
us:     DELAY US_PAD
        LDI   R7, us
        SUB   R3, R3, R4
        JMPA  R7, R3, NEZ           ; US_PAD + 1 + 1 + 2 = 60
        RET
