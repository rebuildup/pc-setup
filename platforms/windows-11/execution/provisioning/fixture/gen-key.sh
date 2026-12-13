#!/bin/bash
# Generate a fresh throwaway fixture ssh keypair and patch the public key
# into setup.ps1. The private key stays operator-local (never
# committed); only agent.pub is tracked.
#
# After rotating the key you MUST rebuild the answer ISO:
#   python3 build-answer-iso.py
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
KEY="$HERE/id_fixture_agent"

if [ ! -f "$KEY" ]; then
  ssh-keygen -t ed25519 -N "" -C "fixture-agent" -f "$KEY" -q
fi

PUB=$(cat "$KEY.pub")
python3 - "$HERE/setup.ps1" "$PUB" <<'PY'
import re, sys
path, pub = sys.argv[1], sys.argv[2]
src = open(path, encoding="utf-8").read()
new, n = re.subn(r"\$pub = '[^']+'", f"$pub = '{pub}'", src)
if n != 1:
    sys.exit(f"expected exactly 1 pubkey line, found {n}")
open(path, "w", encoding="utf-8", newline="").write(new)
print("patched pubkey into setup.ps1")
PY

cp "$KEY.pub" "$HERE/agent.pub"
echo "done. Rebuild the ISO: python3 $HERE/build-answer-iso.py"
