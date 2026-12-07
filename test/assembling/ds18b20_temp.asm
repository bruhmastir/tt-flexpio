; DS18B20 temperature on uio0 (1-Wire, open drain; needs a 4.7 kOhm pull-up to 3.3 V).
; One device on the bus, so Skip ROM addresses it:
;   reset, Skip ROM (0xCC), Convert T (0x44), read slots until the device answers 1 (conversion
;   done, up to 750 ms at 12 bits); reset, Skip ROM, Read Scratchpad (0xBE), 9 bytes.
; Results in the data memory, read by the host with READ_DMEM while the core keeps measuring:
;   SP (0x100-0x108) = scratchpad (0x100 temperature LSB, 0x101 MSB, ..., 0x108 CRC8),
;   PRES (0x109) = presence (0 = a device answered, 1 = none: the program stops).
; Temperature = signed {MSB, LSB} / 16 degrees C. The host checks the CRC (flexpio_host.py).
; Then it starts again, so the scratchpad always holds a recent reading.
;
; Slot timings as in onewire_rom.asm. Bits go LSB first.
; v3: one 16-bit count per wait, BR/BRBIT/DJNZ instead of LDI + JMPA, results in the data memory.
; Registers: R1 byte, R2 bits left, R3 microseconds for `us`, R5 byte index, R6 bit / scratch.

        .equ  BUS, 0x01
        .equ  US_PAD, 58            ; clock in MHz - 2: one `us` loop = 1 us (58 at 60 MHz)
        .equ  SP, 0x100
        .equ  PRES, 0x109

        PINOWN R6, UIO, CLAIM, BUS
start:  OUT_I 0, BUS, Z             ; release the bus
        CALL  reset
        LDI   R1, 0x44              ; Convert T
        CALL  wbyte
busy:   CALL  rbit                  ; the device answers 0 while converting
        BR    EQ, R6, 0, busy
        CALL  reset
        LDI   R1, 0xBE              ; Read Scratchpad
        CALL  wbyte
        LDI   R5, 0
next:   CALL  rbyte
        STORE R1, [SP + R5]+
        BR    LT, R5, 9, next
        JMP   start                 ; measure again

; ---- reset, presence (stored at PRES; none: stop), Skip ROM ----
reset:  OUT_I 0, BUS                ; reset pulse: 480 us low
        LDI   R3, 480
        CALL  us
        OUT_I 0, 0, Z               ; release
        LDI   R3, 70
        CALL  us
        IN_P  R6, UIO, BUS          ; presence: the device holds the bus low
        LDI   R3, 410
        CALL  us                    ; 480 us after the release
        STORE R6, [PRES]
        BR    NE, R6, 0, park       ; no device: stop
        LDI   R1, 0xCC              ; Skip ROM
        JMP   wbyte                 ; wbyte returns for us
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
rnext:  CALL  rbit
        SHR   R1, R1, 1
        BR    EQ, R6, 0, r0
        OR    R1, R1, 0x80
r0:     DJNZ  R2, rnext
        RET

; ---- one read slot: R6 = the bit (0 or 1) ----
rbit:   OUT_I 0, BUS                ; slot starts: 6 us low
        LDI   R3, 6
        CALL  us
        OUT_I 0, 0, Z
        LDI   R3, 9
        CALL  us
        IN_P  R6, UIO, BUS          ; sample 15 us into the slot
        LDI   R3, 55
        JMP   us                    ; to the end of the slot; us returns for us

; ---- wait R3 microseconds (60 cycles each at 60 MHz); R3 = 0 on return ----
us:     DELAY US_PAD
        DJNZ  R3, us                ; US_PAD + 2 = 1 us
        RET
