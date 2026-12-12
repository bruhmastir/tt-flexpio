; FlexPIO v3 bring-up self-test: computes known values in R1-R9 and parks. Drives no pins, so it
; is safe with anything wired up. It writes one word of the data memory (0x3FE) and reads a byte
; of it back, so run it on one core at a time (flexpio_host.py check_all does).
; Expected: R1 1234, R2 0F0F, R3 2143 (ADD), R4 1D3B (XOR), R5 091A (SHR), R6 3412 (SWAP),
;           R7 0012 (STORE.W + LOAD), R8 0000 and R9 000F (DJNZ loop), BRBIT taken (R9 not DEAD).
        LDI   R1, 0x1234
        LDI   R2, 0x0F0F
        ADD   R3, R1, R2
        XOR   R4, R1, R2
        SHR   R5, R1, 1
        SWAP  R6, R1
        CALL  sub
        LDI   R8, 5
        LDI   R9, 0
loop:   ADD   R9, R9, 3
        DJNZ  R8, loop
        BRBIT R1, 2, 1, park        ; bit 2 of 0x1234 is 1: taken
        LDI   R9, 0xDEAD
park:   JMP   park
sub:    STORE.W R1, [0x3FE]
        LOAD  R7, [0x3FF]
        RET
