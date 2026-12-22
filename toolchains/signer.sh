#!/bin/sh
set -eu

IN="$1"
OUT="$2"

{
  cat "$IN"
  echo ""
  echo "--- Specialty Exec Group: signer (exec_compatible_with macOS arm64) ---"
  echo "  signed_on_exec_os : $(uname -sm)"
  echo "  signature         : codesign_sim_sha256:$(cksum "$IN" | awk '{print $1}')"
} > "$OUT"
