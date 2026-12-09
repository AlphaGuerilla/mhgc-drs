#!/bin/sh
# Full check: unit tests, bundle, simulated CSP session, MOTD round trip.
set -e
cd "$(dirname "$0")/.."
luajit tests/run.lua
python3 tools/bundle.py
luajit -bl dist/mhgc_drs.lua > /dev/null
luajit tests/csp_sim.lua
for f in dist/motd_*.txt; do python3 tools/motd.py --decode "$f" > /dev/null; done
echo CHECK OK
