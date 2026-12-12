; bring-up: host FIFO echo with an IRQ after each byte
loop:   PULL R1
        ADD R1, R1, #1
        PUSH R1
        IRQ
        JMP loop
