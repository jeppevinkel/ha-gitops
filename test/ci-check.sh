#!/usr/bin/env bash
# Exercise the template's CI check (stub secrets + check_config) the way the
# GitHub workflow runs it, against a valid and two invalid configurations.
set -euo pipefail
cd "$(dirname "$0")"
IMG=ha-gitops-ci-test
VOL=ha-gitops-ci-test
HA=homeassistant/home-assistant:2026.12.0
docker build -q -t "$IMG" .. > /dev/null
docker volume rm -f "$VOL" > /dev/null
trap 'docker volume rm -f "$VOL" > /dev/null' EXIT

# Build a repo-like dir: template files + config + sops-encrypted secrets (typed).
docker run --rm -i -v "$VOL:/config" --entrypoint bash "$IMG" -c '
  set -e
  cp -r /usr/share/ha-gitops/template/. /config/
  cd /config
  age-keygen -o /tmp/key 2>/dev/null
  printf "creation_rules:\n  - age: %s\n" "$(age-keygen -y /tmp/key)" > .sops.yaml
  printf "echo_value: hello\nport: 8080\nlatitude: 55.6\n" > secrets.yaml
  sops encrypt secrets.yaml > secrets.sops.yaml && rm secrets.yaml
  cat > configuration.yaml << EOF
homeassistant:
  latitude: !secret latitude
automation: !include automations.yaml
template:
  - sensor:
      - name: Echo
        state: !secret echo_value
EOF
  echo "[]" > automations.yaml
  echo 2026.12.0 > .HA_VERSION
'

ci() { # mirror of .github/workflows/check-config.yaml
  # (sed: don't let the expected failures below show up as GitHub annotations)
  docker run --rm -v "$VOL:/config" --entrypoint sh "$HA" -c '
    set -e
    python /config/.github/scripts/stub_secrets.py > /config/secrets.yaml
    rc=0
    python -m homeassistant --script check_config --config /config > /tmp/out 2>&1 || rc=$?
    cat /tmp/out
    if grep -q "^ERROR:" /tmp/out; then echo "::error::Errors logged during config check"; exit 1; fi
    exit $rc
  ' 2>&1 | sed "s/::error::/[error] /"
  return "${PIPESTATUS[0]}"
}
edit() { docker run --rm -v "$VOL:/config" --entrypoint sh "$IMG" -c "$1"; }

echo "=== valid config"
ci && echo "PASS: valid config passes"

echo "=== YAML syntax error"
edit 'echo "- alias: [oops" > /config/automations.yaml'
if ci; then echo "FAIL: broken YAML passed"; exit 1; else echo "PASS: broken YAML fails CI"; fi

echo "=== semantically invalid automation"
edit 'printf -- "- id: x\n  alias: Bad\n  triggers: [{trigger: no_such_trigger}]\n  actions: []\n" > /config/automations.yaml'
if ci; then echo "FAIL: invalid automation passed"; exit 1; else echo "PASS: invalid automation fails CI"; fi
