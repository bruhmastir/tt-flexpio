; FlexPIO example: low-speed USB (1.5 Mbit/s) packet transmitter, core 0: the line coder.
; Core 1 (usb_ls_packet.asm) reads the packet the host wrote into the data memory, computes its
; CRC16 and sends every byte, starting with SYNC (0x80), through the mailbox. Core 0 turns the bytes
; into D+/D- levels: NRZI (a 0 bit toggles the line, a 1 keeps it), bit stuffing (a 0 after six 1s),
; and the end of packet (SE0 for 2 bits, J for 1 bit, then release). 40 clocks per bit at 60 MHz.
; The packet ends when core 1 has no more bytes queued at a byte boundary (MBOX IN). Then core 0
; releases the lines and waits for the next packet: the host sends any number of packets by
; writing the data memory, with no reload (v3; v2 generated and reloaded a program per packet).
; Every path between two OUT_P is exactly 40 cycles; every control instruction costs 2 cycles.
; Run by test_usb_ls_tx (test/test.py), which decodes the pins with its own NRZI decoder.
;
; Low-speed line states (D+ = uio0, D- = uio1): J = D- high (10), K = D+ high (01), SE0 = 00.
;
; R1 byte  R2 bit mask (1, 2, 4 ... 0x80, then 0x100 = byte done)  R3 line state  R4 ones tracker
; R5 = 3 (pin mask, and the toggle)  R6 scratch

        PINOWN R6, UIO, CLAIM, 0x03 ; D+ and D-
        LDI   R5, 3
next:   RECV  R1, 1             ; first byte (SYNC); waits for core 1
        LDI   R3, 0x02          ; J
        OUT_P R3, R5            ; drive idle J for about a bit before SYNC
        LDI   R4, 1             ; ones tracker: doubles on each 1, bit 6 set = six 1s in a row
        LDI   R2, 1
        DELAY 29                ; t3 .. t31; `bit` at t32, its OUT_P at t40
bit:    AND   R6, R1, R2        ; t32 (counting from the previous OUT_P)
        ADD   R2, R2, R2
        BR    NE, R6, 0, one
        XOR   R3, R3, R5        ; 0: toggle the line
        LDI   R4, 1             ;    and reset the ones count
        JMP   emit
one:    ADD   R4, R4, R4        ; 1: keep the line, count it
        DELAY 1
        JMP   emit
emit:   OUT_P R3, R5            ; t0: the bit goes out
        BRBIT R4, 6, 1, stuff   ; six 1s: the next bit is a stuffed 0
        BRBIT R2, 8, 1, nextb   ; byte done (the mask passed bit 7)
        DELAY 25
        JMP   bit               ; `bit` at t32: next OUT_P at t40
stuff:  XOR   R3, R3, R5        ; t3
        LDI   R4, 1
        DELAY 33
        JMP   emit              ; t40
nextb:  MBOX  R6, IN            ; t5
        BRBIT R6, 1, 0, eop     ; nothing more from core 1: end of packet
        RECV  R1, 1             ; t8 (a byte is already queued: 1 cycle)
        LDI   R2, 1
        DELAY 20
        JMP   bit               ; `bit` at t32
eop:    DELAY 32                ; t8
        OUT_P R0, R5            ; t40: SE0
        LDI   R3, 0x02
        DELAY 78
        OUT_P R3, R5            ; t120: J
        DELAY 39
        OUT_P R0, R0, Z         ; t160: release D+ and D-
        JMP   next              ; wait for the next packet
