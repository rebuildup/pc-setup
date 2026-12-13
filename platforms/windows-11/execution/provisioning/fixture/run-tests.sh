#!/bin/bash
# Run boundary-tests.ps1 -FixtureMode inside the fixture VM.
# Prerequisite: Windows install finished, sshd up on SSH_PORT, agent
# pubkey auth working (setup.ps1 materializes the profile).
#
# Usage: ./run-fixture-tests.sh [key-path] [user@host] [ssh-port]
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
KEY=${1:-$HERE/id_fixture_agent}
TARGET=${2:-agent@127.0.0.1}
PORT=${3:-2223}
SSH="ssh -i $KEY -p $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"
SCP="scp -i $KEY -P $PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10"

echo "== sshd reachability =="
$SSH "$TARGET" "powershell -NoProfile -Command \"[System.Diagnostics.Process]::GetCurrentProcess().SessionId\"" || {
  echo "ssh failed: check install completion, agent profile, and key auth" >&2
  exit 1
}

echo "== uploading boundary-tests.ps1 =="
$SCP "$HERE/../../probes/boundary-tests.ps1" "$TARGET:C:/fixture/boundary-tests.ps1"

echo "== running -FixtureMode =="
$SSH "$TARGET" "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\fixture\\boundary-tests.ps1 -FixtureMode -ExpectedUser agent -InteractiveUser fixture -FixtureDir C:\\fixture" | tee "$HERE/fixture-test-output.txt"
