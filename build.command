#!/bin/bash
# Double-click in Finder: builds AIFF Splitter and writes the log to build.log
cd "$(dirname "$0")"
./build.sh 2>&1 | tee build.log
echo "EXIT=${PIPESTATUS[0]}" >> build.log
echo ""
echo "Log saved to build.log — you can close this window."
