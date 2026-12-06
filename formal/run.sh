#!/bin/sh
# Runs every formal check. Needs SymbiYosys (sby), yosys, yosys-abc, yosys-smtbmc and z3 on PATH
# (for example from the OSS CAD Suite).
set -e
cd "$(dirname "$0")"
for f in *.sby; do
	sby -f "$f"
done
