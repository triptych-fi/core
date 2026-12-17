#!/usr/bin/env bash
# Run after lake build Triptych. Reproduce the capped-sale error in the success theorem.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -f "$work/Capped.lean" "$work/output"; rmdir "$work"' EXIT
sed 's/owed floor true = some r/owed floor false = some r/' Triptych/Proofs/Deleverage.lean > "$work/Capped.lean"
grep -q 'owed floor false = some r' "$work/Capped.lean"
if lake env lean "$work/Capped.lean" > "$work/output" 2>&1; then
  echo "A capped sale still proved conservation without a refund"
  exit 1
fi
grep -q 'omega could not prove' "$work/output" || { cat "$work/output"; exit 1; }
echo "Capped sale fails the no-refund proof as expected"
