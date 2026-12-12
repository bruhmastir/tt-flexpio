#!/bin/sh
# Runs every formal check (about 10 minutes plus host_flags.sby; core.sby is the longest: ABC bmc3 to depth 20).
# Needs SymbiYosys (sby), yosys, yosys-abc, yosys-smtbmc and z3 on PATH
# (for example from the OSS CAD Suite).
set -e
cd "$(dirname "$0")"
for f in *.sby; do
	sby -f "$f"
done
