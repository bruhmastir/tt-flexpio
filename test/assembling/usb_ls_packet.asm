; FlexPIO example: low-speed USB packet builder, core 1. See usb_ls_tx.asm for core 0's line coder.
; v3: the host writes the packet into the data memory while both cores run, then sets GO:
;   GO  (word 0x000): nonzero = a packet is ready; the core sets it back to 0 once every byte is
;                     queued for core 0, so the host knows it may write the next packet
;   PID (0x002), LEN (0x003, 0-8), PAY (0x004 ...): the payload bytes
; The core computes the CRC16 (CRC-16/USB: reflected polynomial 0xA001, start FFFF, inverted at
; the end) with SHR and XOR on 16-bit registers, then queues SYNC, PID, payload and CRC (low byte
; first) for core 0, which sends every byte LSB first.
;
; R1 byte  R2 bits left  R3 CRC  R4 index  R5 length  R7 = 0xA001

        .equ  GO,  0x000
        .equ  PID, 0x002
        .equ  LEN, 0x003
        .equ  PAY, 0x004

        LDI   R7, 0xA001
wait:   LOAD.W R1, [GO]
        BR    EQ, R1, 0, wait
        LOAD  R5, [LEN]
        LDI   R3, 0xFFFF
        LDI   R4, 0
        BR    EQ, R5, 0, crcdone
cloop:  LOAD  R1, [PAY + R4]+
        XOR   R3, R3, R1
        LDI   R2, 8
cbit:   BRBIT R3, 0, 0, c0      ; LSB 0: just shift
        SHR   R3, R3, 1
        XOR   R3, R3, R7
        JMP   cnext
c0:     SHR   R3, R3, 1
cnext:  DJNZ  R2, cbit
        BR    LT, R4, R5, cloop
crcdone: NOT  R3, R3
        LDI   R1, 0x80          ; SYNC
        SEND  0, R1
        LOAD  R1, [PID]
        SEND  0, R1
        LDI   R4, 0
        BR    EQ, R5, 0, sendcrc
sloop:  LOAD  R1, [PAY + R4]+
        SEND  0, R1
        BR    LT, R4, R5, sloop
sendcrc: SEND 0, R3             ; CRC low byte (core 0 sends bits 7:0)
        SWAP  R3, R3
        SEND  0, R3             ; CRC high byte
        STORE.W R0, [GO]
        JMP   wait
