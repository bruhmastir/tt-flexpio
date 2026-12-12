; FlexPIO example: a low-speed USB device answering control transfers (one core, core 0).
; D+ on uio0, D- on uio1, 40 clocks per bit (1.5 Mbit/s at 60 MHz).
; The serial unit undoes NRZI and bit stuffing and finds the end of packet (SERMODE STUFF, SE0),
; follows the host's clock (RESYNC) and feeds the CRC unit; the program checks the token CRC5
; and the data CRC16, answers SETUP with ACK, answers IN with descriptor data from the data memory
; (DATA1, DATA0, ... in packets of up to 8 bytes) and ACKs the status stage (OUT).
;
; Data memory:
;   0x000-0x003  counters: SETUPs acknowledged, data packets the host acknowledged, OUTs
;                acknowledged, packets dropped (bad CRC or length)
;   0x010-0x01F  the last packet received (after the PID)
;   0x200 + 32 * type   descriptors, written by the host (type 1 = device at 0x220, 2 = configuration
;                at 0x240); the first byte (bLength) is the length sent
; GET_DESCRIPTOR (bmRequestType 0x80, bRequest 6) selects the descriptor by the high byte of
; wValue and sends min(wLength, bLength) bytes. Any other request is acknowledged and gets a
; zero-length data stage. The device address is R14 (0).
;
; R0 = 0, R1 PID / byte, R2 PID / count, R3 send pointer, R4 bytes received, R5-R6 scratch,
; R7 CRC after a packet, R8 next descriptor byte, R9 bytes left to send, R10 next data PID,
; R11 scratch, R12-R13 CRC configuration, R14 device address, R15 flag

        .equ  NSETUP, 0x000
        .equ  NIN,    0x001
        .equ  NOUT,   0x002
        .equ  NBAD,   0x003
        .equ  BUF,    0x010
        .equ  BUF1,   0x011
        .equ  BUF3,   0x013
        .equ  BUF6,   0x016
        .equ  DESC,   0x200

        LDI   R12, 0                ; CRC-16/USB: reflected 0x8005 = 0xA001, start 0xFFFF
        LDI   R13, 0xA001
        CRCCFG R12, R13, POLY
        LDI   R13, 0xFFFF
        CRCCFG R12, R13, INIT
        PINOWN R5, UIO, CLAIM, 0x03 ; D+ and D-
        RATE  40
        STORE.W R0, [NSETUP]        ; clear the four counters
        STORE.W R0, [NOUT]
        LDI   R14, 0
        LDI   R9, 0
        LDI   R10, 0x4B

main:   CALL  rxpkt
        BR    EQ, R2, 0x2D, setup
        BR    EQ, R2, 0x69, in
        BR    EQ, R2, 0xE1, out
        JMP   main                  ; anything else: ignored

setup:  CALL  tokchk
        BR    NE, R15, 0, main
        CALL  rxpkt                 ; DATA0 with the 8-byte request
        BR    NE, R2, 0xC3, main
        BR    NE, R4, 10, bad       ; 8 bytes + CRC16
        LDI   R11, 0xB001           ; CRC-16/USB residue of a good packet
        BR    NE, R7, R11, bad
        LDI   R9, 0
        LOAD  R5, [BUF]             ; bmRequestType
        LOAD  R6, [BUF1]            ; bRequest
        BR    NE, R5, 0x80, sack
        BR    NE, R6, 6, sack
        LOAD  R5, [BUF3]            ; descriptor type
        SHL   R5, R5, 5
        ADD   R8, R5, DESC
        LOAD  R9, [R8]              ; bLength
        LOAD.W R6, [BUF6]           ; wLength
        BR    GE, R6, R9, sack
        MOV   R9, R6
sack:   LDI   R10, 0x4B             ; the data stage starts with DATA1
        LOAD  R5, [NSETUP]
        ADD   R5, R5, 1
        STORE R5, [NSETUP]
        LDI   R1, 0xD2              ; ACK
        LDI   R15, 1
        CALL  txpkt
        JMP   main

in:     CALL  tokchk
        BR    NE, R15, 0, main
        LDI   R2, 8
        BR    GE, R9, 8, in8
        MOV   R2, R9
in8:    MOV   R11, R2
        MOV   R1, R10
        MOV   R3, R8
        LDI   R15, 0
        CALL  txpkt
        CALL  rxpkt                 ; the host's handshake
        BR    NE, R2, 0xD2, main    ; no ACK: the same data again on the next IN
        ADD   R8, R8, R11
        SUB   R9, R9, R11
        XOR   R10, R10, 0x88        ; DATA1 <-> DATA0
        LOAD  R5, [NIN]
        ADD   R5, R5, 1
        STORE R5, [NIN]
        JMP   main

out:    CALL  tokchk
        BR    NE, R15, 0, main
        CALL  rxpkt                 ; the data packet (status stage: zero length)
        LDI   R11, 0xB001
        BR    NE, R7, R11, bad
        LOAD  R5, [NOUT]
        ADD   R5, R5, 1
        STORE R5, [NOUT]
        LDI   R1, 0xD2
        LDI   R15, 1
        CALL  txpkt
        JMP   main

bad:    LOAD  R5, [NBAD]            ; no handshake: the host times out and retries
        ADD   R5, R5, 1
        STORE R5, [NBAD]
        JMP   main

; rxpkt: wait for a packet and receive it. Out: R2 = PID, R4 = bytes after the PID (stored at
; BUF), R7 = the low half of the CRC register over those bytes.
rxpkt:  SERMODE PLAIN               ; a new line code resets the NRZI and stuffing state
        SERMODE STUFF, SE0, RESYNC
        LDI   R4, 0
        WAIT  UIO, 0b01, 0b11       ; K (D+ high, D- low): the first bit of SYNC. Both pins, so the
                                    ; SE0 of the last end of packet (both low) does not match
        IN_S  R1, 1, 8, PAIR 0      ; SYNC (D- data, D+ for SE0)
        IN_S  R2, 1, 8, PAIR 0      ; PID
        SERMODE STUFF, SE0, RESYNC, CRC
        CRCRD R0, L, CLR
rd:     IN_S  R1, 1, 8, PAIR 0
        BRBIT R1, 15, 1, re         ; SE0: end of packet
        STORE R1, [BUF + R4]+
        JMP   rd
re:     CRCRD R7, L
        RET

; tokchk: R15 = 0 if the token in BUF is for this device (R14), endpoint 0, with a good CRC5.
tokchk: LDI   R15, 1
        BR    NE, R4, 2, tkr
        LOAD  R5, [BUF]             ; address [6:0], endpoint bit 0 in [7]
        LOAD  R6, [BUF1]            ; endpoint bits 3:1 in [2:0], CRC5 in [7:3]
        AND   R1, R6, 7
        SHL   R1, R1, 8
        OR    R1, R1, R5            ; the 11 bits
        BR    NE, R1, R14, tkr      ; another address or endpoint
        LDI   R13, 0x14             ; CRC5: reflected 0x05 = 0x14, start 0x1F
        CRCCFG R12, R13, POLY
        LDI   R13, 0x1F
        CRCCFG R12, R13, INIT
        CRCRD R0, L, CLR
        CRC   R1, 11, LSB
        CRCRD R5, L
        XOR   R5, R5, 0x1F
        AND   R5, R5, 0x1F
        SHR   R6, R6, 3
        BR    NE, R5, R6, tkc
        LDI   R15, 0
tkc:    LDI   R13, 0xA001           ; back to CRC-16/USB
        CRCCFG R12, R13, POLY
        LDI   R13, 0xFFFF
        CRCCFG R12, R13, INIT
tkr:    RET

; txpkt: send PID R1, then (R15 = 0) R2 bytes from the data memory at R3 and their CRC16.
; It first waits so the packet starts 2-7.5 bit times after the host's end of packet.
txpkt:  DELAY 150
        SERMODE PLAIN
        SERMODE STUFF, DIFF, CHAIN
        CRCRD R0, L, CLR
        LDI   R5, 0x02
        LDI   R6, 3
        OUT_P R5, UIO, R6           ; idle J (D- high) before SYNC
        DELAY 30
        LDI   R5, 0x80
        OUT_S R5, 1, 8, PAIR 0      ; SYNC: the serial unit drives D- and its complement on D+
        OUT_P R0, R0, Z             ; the core lets go: the pins follow the serial unit until it ends
        OUT_S R1, 1, 8, PAIR 0      ; PID
        BR    NE, R15, 0, teop      ; handshake: PID only
        BR    EQ, R2, 0, tcrc
tb:     LOAD  R5, [R3]+
        CRC   R5, 8, LSB
        OUT_S R5, 1, 8, PAIR 0
        DJNZ  R2, tb
tcrc:   CRCRD R5, L
        NOT   R5, R5                ; CRC-16/USB final XOR
        OUT_S R5, 1, 8, PAIR 0
        SWAP  R5, R5
        OUT_S R5, 1, 8, PAIR 0
teop:   OUT_S R0, 1, 2, PAIR 0, SE0 ; EOP: SE0 for 2 bits
        LDI   R5, 1
        OUT_S R5, 1, 1, PAIR 0      ; then J for 1 bit; then the pins are released
        DELAY 130                   ; chained transfers complete early: wait for the last bits
        RET
