; bring-up (tools/board/bringup.py): claim uio[7:0] and uo[6:0], then every byte from the host goes
; out on both groups and back to the host
        PINOWN R0, UIO, CLAIM, #0xFF
        PINOWN R0, UO, CLAIM, #0x7F
        LDI R2, #0xFF
        LDI R3, #0x7F
loop:   PULL R1
        OUT_P R1, UIO, R2
        OUT_P R1, UO, R3
        PUSH R1
        JMP loop
