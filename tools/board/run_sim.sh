#!/bin/sh
# Runs the bring-up script against the RTL with the simulated demo board (tools/board/test_bringup.py).
# Needs cocotb and iverilog on PATH. Builds in its own sim_build directory, so test/ results are untouched.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here/../../test"
make -B COCOTB_TEST_MODULES=test_bringup SIM_BUILD=sim_build/bringup COCOTB_RESULTS_FILE=results-bringup.xml \
	PYTHONPATH="$here:$here/../../test/host:$here/../../test:$PYTHONPATH"
