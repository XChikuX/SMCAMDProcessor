#!/bin/sh
# Read-only probe of the SD card (disk9 by default): prints the first sectors
# and checks that two reads of the same 1 MB give identical data.
D=${1:-disk9}
echo "Read-only probe of /dev/$D (nothing is written). Enter your Mac password if asked."
sudo -v || exit 1
echo "--- sector 0 (MBR / protective MBR):"
sudo dd if=/dev/r$D bs=512 count=1 2>/dev/null | xxd | tail -6
echo "--- sector 1 (GPT header should start with 'EFI PART'):"
sudo dd if=/dev/r$D bs=512 skip=1 count=1 2>/dev/null | xxd | head -3
echo "--- sector 2048 (typical start of the first partition):"
sudo dd if=/dev/r$D bs=512 skip=2048 count=1 2>/dev/null | xxd | head -4
echo "--- repeatability (same 1 MB read twice):"
a=$(sudo dd if=/dev/r$D bs=1m count=1 2>/dev/null | shasum | cut -c1-16)
b=$(sudo dd if=/dev/r$D bs=1m count=1 2>/dev/null | shasum | cut -c1-16)
echo "read 1: $a"; echo "read 2: $b"
[ "$a" = "$b" ] && echo "SAME" || echo "DIFFERENT (reads are unstable)"
echo "--- all-zero check of the first 1 MB:"
z=$(sudo dd if=/dev/r$D bs=1m count=1 2>/dev/null | LC_ALL=C tr -d '\000' | wc -c | tr -d ' ')
echo "non-zero bytes in first 1 MB: $z"
echo "PROBE DONE"
