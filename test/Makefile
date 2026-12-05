# Makefile
# See https://docs.cocotb.org/en/stable/quickstart.html for more info

# defaults
SIM ?= icarus
FST ?= -fst # Use more efficient FST format
TOPLEVEL_LANG ?= verilog
SRC_DIR = $(PWD)/../src
# PROJECT_SOURCES = project.v
# List all Verilog files needed for the simulation
PROJECT_SOURCES += project.v
PROJECT_SOURCES += program_counter.v
PROJECT_SOURCES += instruction_memory.v
PROJECT_SOURCES += imem.v
PROJECT_SOURCES += register_file.v
PROJECT_SOURCES += instruction_decoder.v
PROJECT_SOURCES += alu.v
PROJECT_SOURCES += jump_unit.v
PROJECT_SOURCES += pin_driver.v
PROJECT_SOURCES += loader.v
PROJECT_SOURCES += stall_unit.v
PROJECT_SOURCES += serial_unit.v
PROJECT_SOURCES += pio_core.v
PROJECT_SOURCES += config_regs.v
PROJECT_SOURCES += mailbox.v

ifneq ($(GATES),yes)

# RTL simulation:
SIM_BUILD				= sim_build/rtl
VERILOG_SOURCES += $(addprefix $(SRC_DIR)/,$(PROJECT_SOURCES))
# SRAM macro simulation model (copied from the IHP PDK, sg13cmos5l_sram, Apache-2.0)
VERILOG_SOURCES += $(PWD)/sram_model/RM_IHPSG13_2P_256x16_c2_bm_bist.v
VERILOG_SOURCES += $(PWD)/sram_model/RM_IHPSG13_2P_core_behavioral_bm_bist_ideal.v
COMPILE_ARGS    += -DFUNCTIONAL

else

# Gate level simulation:
SIM_BUILD				= sim_build/gl
COMPILE_ARGS    += -DGL_TEST
COMPILE_ARGS    += -DFUNCTIONAL
COMPILE_ARGS    += -DSIM
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_io/verilog/sg13cmos5l_io.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_udp.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_stdcell/verilog/sg13cmos5l_stdcell.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/verilog/RM_IHPSG13_2P_256x16_c2_bm_bist.v
VERILOG_SOURCES += $(PDK_ROOT)/ihp-sg13cmos5l/libs.ref/sg13cmos5l_sram/verilog/RM_IHPSG13_2P_core_behavioral_bm_bist_ideal.v

# this gets copied in by the GDS action workflow
VERILOG_SOURCES += $(PWD)/gate_level_netlist.v

endif

# Allow sharing configuration between design and testbench via `include`:
COMPILE_ARGS 		+= -I$(SRC_DIR)

# Include the testbench sources:
VERILOG_SOURCES += $(PWD)/tb.v
TOPLEVEL = tb

# List test modules to run, separated by commas and without the .py suffix:
COCOTB_TEST_MODULES = test

# include cocotb's make rules to take care of the simulator setup
include $(shell cocotb-config --makefiles)/Makefile.sim
