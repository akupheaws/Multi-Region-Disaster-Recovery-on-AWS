#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
python3 -m zipfile -c "$root/infra/.probe.zip" "$root/infra/probe.py"
