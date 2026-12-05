; FlexPIO example: low-speed USB packet builder, core 1 (page 1).
; See usb_ls_tx.asm for core 0's line coder.
; Builds a DATA0 packet with payload FC FF 48 and its CRC16 (polynomial 0x8005, start FFFF,
; inverted at the end), then queues SYNC, PID, payload and CRC for core 0.
; There is no shift-right instruction, so the CRC runs non-reflected (shifting left) over the
; bits in the order they are sent, LSB first; then each CRC byte is inverted and bit-reversed,
; because core 0 sends bytes LSB first and the CRC goes out from bit 15 down.
;
; R1 byte  R2 bit mask  R3:R4 CRC  R5 R6 scratch  R7 jump target

        LDI   R3, 0xFF
        LDI   R4, 0xFF
        LDI   R1, 0xFC
        CALL  crc8
        LDI   R1, 0xFF
        CALL  crc8
        LDI   R1, 0x48
        CALL  crc8
        NOT   R1, R3
        CALL  rev
        MOV   R3, R5            ; first CRC byte
        NOT   R1, R4
        CALL  rev
        MOV   R4, R5            ; second CRC byte

        LDI   R1, 0x80          ; SYNC
        SEND  0, R1
        LDI   R1, 0xC3          ; PID: DATA0
        SEND  0, R1
        LDI   R1, 0xFC
        SEND  0, R1
        LDI   R1, 0xFF
        SEND  0, R1
        LDI   R1, 0x48
        SEND  0, R1
        SEND  0, R3
        SEND  0, R4
done:   JMP   done

; CRC16 of the byte in R1, LSB first, into R3:R4
crc8:   LDI   R2, 1
cbit:   AND   R5, R1, R2
        LDI   R6, 0
        LDI   R7, c0
        JMPA  R7, R5, EQZ
        LDI   R6, 0x80
c0:     XOR   R6, R6, R3        ; bit 7 = data bit XOR CRC bit 15
        ADD   R3, R3, R3        ; CRC <<= 1
        LDI   R7, c1
        JMPA  R7, R4, BIT0 7
        LDI   R5, 1
        OR    R3, R3, R5        ; carry from the low byte
c1:     ADD   R4, R4, R4
        LDI   R7, c2
        JMPA  R7, R6, BIT0 7
        LDI   R5, 0x80          ; CRC ^= 0x8005
        XOR   R3, R3, R5
        LDI   R5, 0x05
        XOR   R4, R4, R5
c2:     ADD   R2, R2, R2
        LDI   R7, cbit
        JMPA  R7, R2, NEZ
        RET

; R5 = R1 with its bits reversed
rev:    LDI   R5, 0
        LDI   R2, 1
rbit:   ADD   R5, R5, R5
        AND   R6, R1, R2
        LDI   R7, r0
        JMPA  R7, R6, EQZ
        LDI   R6, 1
        OR    R5, R5, R6
r0:     ADD   R2, R2, R2
        LDI   R7, rbit
        JMPA  R7, R2, NEZ
        RET
