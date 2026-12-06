; FlexPIO bring-up self-test: computes known values in R1-R7 and parks. Drives no pins, so it
; is safe with anything wired up. flexpio_host.py has these words built in (check_all) and runs
; them on both cores (page 0 and page 1: the LOAD reads the core's own data page).
; Expected: R1 5A, R2 0F, R3 69 (ADD), R4 55 (XOR), R5 2D (SHR), R6 A5 (SWAP), R7 C3 (LOAD H).
        LDI   R1, 0x5A
        LDI   R2, 0x0F
        ADD   R3, R1, R2
        XOR   R4, R1, R2
        SHR   R5, R1
        SWAP  R6, R1
        LDI   R7, table
        CALL  sub
park:   JMP   park
sub:    LOAD  R7, R7, H
        RET
table:  .word 0xC33C
