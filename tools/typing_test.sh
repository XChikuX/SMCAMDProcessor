#!/bin/sh
# Typing test: sample interrupt counters while the user types on the built-in
# (physical) keyboard, with a per-second record of when macOS received input.
cd "$(dirname "$0")/.." || exit 1
echo ''
echo 'TYPING TEST - built-in PHYSICAL keyboard. Do not touch the trackpad.'
echo 'At GO, keep pressing keys (any keys, fast) until STOP.'
echo 'Do not wait for letters to appear - they will lag. Just keep pressing.'
echo ''
printf 'Press Enter when ready (it may take ~2 s to register)... '
read _
for n in 5 4 3 2 1; do echo "   starting in $n ..."; sleep 1; done
TRACK_HID=1 python3 -I tools/irqrate.py "${1:-20}" all
