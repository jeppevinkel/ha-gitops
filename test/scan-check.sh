#!/usr/bin/env bash
# Plaintext-secret scanner: every line in leaks.yaml must be flagged, nothing in clean.yaml.
set -euo pipefail
cd "$(dirname "$0")"
IMG=ha-gitops-scan-test
docker build -q -t "$IMG" .. > /dev/null
scan() { tar -C scan -c . | docker run --rm -i --entrypoint bash "$IMG" -c "mkdir -p /config && tar -x -C /config && ha-gitops scan ${1:-}" 2>&1 || true; }

expected=$(grep -cv '^[a-z_]*:$' scan/leaks.yaml) # all lines except bare parent keys
out=$(scan leaks.yaml)
echo "$out"
flagged=$(grep -c '^leaks.yaml:' <<< "$out" || true)
[[ $flagged == "$expected" ]] || { echo "FAIL: flagged $flagged of $expected leak lines"; exit 1; }
echo "PASS: all $expected leak lines flagged"

out=$(scan clean.yaml)
echo "$out"
grep -q '^clean.yaml:' <<< "$out" && { echo "FAIL: false positives in clean.yaml"; exit 1; }
echo "PASS: no false positives"

out=$(scan)
grep -q 'leaks.yaml:' <<< "$out" || { echo "FAIL: default scan missed leaks.yaml"; exit 1; }
echo "PASS: default scan covers all YAML files"
docker image rm "$IMG" > /dev/null
