#!/usr/bin/env bash
# Run one of the small Verilog testbenches.
#   ./run.sh pins     -> test/pins/tb_pins.v
#   ./run.sh stall    -> test/stall/tb_stall.v
#   ./run.sh imem2p   -> test/imem2p/tb_imem2p.v (two-port memory alone; IVFLAGS=-DIMEM_SRAM for the SRAM build)
#   ./run.sh pindrv   -> test/pindrv/tb_pindrv.v (two-core pin driver alone)
#   ./run.sh mbox     -> test/mbox/tb_mbox.v (mailboxes alone; IVFLAGS=-DMBOX_D1 for depth 1)
# Waveform: test/<name>/tb_<name>.vcd
set -e
name="${1:?usage: ./run.sh <test name, e.g. pins or stall>}"
here="$(cd "$(dirname "$0")" && pwd)"
src="${SRC_DIR:-$here/../src}"
cd "$here/$name"
iverilog -g2012 -DFUNCTIONAL ${IVFLAGS:-} -I "$src" -I "$here/common" -o "tb_$name.vvp" "tb_$name.v" \
	"$src/project.v" "$src/program_counter.v" "$src/instruction_memory.v" "$src/imem.v" \
	"$src/instruction_decoder.v" "$src/register_file.v" "$src/alu.v" \
	"$src/jump_unit.v" "$src/pin_driver.v" "$src/loader.v" "$src/stall_unit.v" \
	"$src/serial_unit.v" "$src/pio_core.v" "$src/config_regs.v" "$src/mailbox.v" \
	"$here/sram_model/RM_IHPSG13_2P_256x16_c2_bm_bist.v" \
	"$here/sram_model/RM_IHPSG13_2P_core_behavioral_bm_bist_ideal.v"
vvp -n "tb_$name.vvp" | grep -v -E "Not enough words|No such file|Unable to open"
