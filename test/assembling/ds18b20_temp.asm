; DS18B20 temperature on pin 0 (1-Wire, open drain; needs a 4.7 kOhm pull-up to 3.3 V).
; One device on the bus, so Skip ROM addresses it:
;   reset, Skip ROM (0xCC), Convert T (0x44), read slots until the device answers 1 (conversion
;   done, up to 750 ms at 12 bits); reset, Skip ROM, Read Scratchpad (0xBE), 9 bytes.
; Results, as {0, byte} words of the data page: 0xF0-0xF8 = scratchpad (0xF0 temperature LSB,
; 0xF1 MSB, ..., 0xF8 CRC8), 0xF9 = presence (0 = a device answered, 1 = none: the program stops).
; Temperature = signed {MSB, LSB} / 16 degrees C. The host checks the CRC (flexpio_host.py).
; Then it starts again, so the scratchpad always holds a recent reading.
;
; Slot timings as in onewire_rom.asm. Bits go LSB first.
; Registers: R1 byte, R2 bits left, R3 microseconds for `us`, R4 = 1, R5 store address,
;            R6 bit / scratch, R7 scratch.

        .equ  BUS, 0x01
        .equ  US_PAD, 56            ; clock in MHz - 4: one `us` loop = 1 us (56 at 60 MHz)

start:  LDI   R4, 1
        OUT_I 0, BUS, Z             ; release the bus
        CALL  reset
        LDI   R1, 0x44              ; Convert T
        CALL  wbyte
busy:   CALL  rbit                  ; the device answers 0 while converting
        LDI   R7, busy
        JMPA  R7, R6, EQZ
        CALL  reset
        LDI   R1, 0xBE              ; Read Scratchpad
        CALL  wbyte
        LDI   R5, 0xF0
next:   CALL  rbyte
        STORE R5, R0, R1
        ADD   R5, R5, R4
        LDI   R6, 0xF9
        LDI   R7, next
        JMPB  R7, R5, R6, LT
        JMP   start                 ; measure again

; ---- reset, presence (stored at 0xF9; none: stop), Skip ROM ----
reset:  OUT_I 0, BUS                ; reset pulse: 480 us low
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
        LDI   R5, 0xF9
        STORE R5, R0, R6
        LDI   R7, park
        JMPA  R7, R6, NEZ           ; no device: stop
        LDI   R1, 0xCC              ; Skip ROM
        JMP   wbyte                 ; wbyte returns for us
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
rnext:  CALL  rbit
        SHR   R1, R1
        LDI   R7, r0
        JMPA  R7, R6, EQZ
        LDI   R6, 0x80
        OR    R1, R1, R6
r0:     SUB   R2, R2, R4
        LDI   R7, rnext
        JMPA  R7, R2, NEZ
        RET

; ---- one read slot: R6 = the bit (0 or 1) ----
rbit:   OUT_I 0, BUS                ; slot starts: 6 us low
        LDI   R3, 6
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 9
        CALL  us
        IN_P  R6, R4                ; sample 15 us into the slot
        LDI   R3, 55
        JMP   us                    ; to the end of the slot; us returns for us

; ---- wait R3 microseconds (60 cycles each at 60 MHz); R3 = 0 on return ----
us:     DELAY US_PAD
        LDI   R7, us
        SUB   R3, R3, R4
        JMPA  R7, R3, NEZ           ; US_PAD + 1 + 1 + 2 = 60
        RET
