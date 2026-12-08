#!/usr/bin/env bash
# Tests check-config/check.py (the CI check action) the way action.yml runs it,
# against a config with sops-encrypted secrets and a set of good/bad variations.
set -euo pipefail
cd "$(dirname "$0")"
HA=homeassistant/home-assistant:${HA_VERSION:-2026.12.1}
IMG=ha-gitops-ci-test
VOL=ha-gitops-ci-test
CHECK=ha-gitops-ci-check
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; exit 1; }
docker build -q -t "$IMG" .. > /dev/null
docker volume rm -f "$VOL" "$CHECK" > /dev/null
trap 'docker volume rm -f "$VOL" "$CHECK" > /dev/null; docker image rm "$IMG" > /dev/null 2>&1 || true' EXIT
tar -C ../check-config -c . | docker run --rm -i -v "$CHECK:/c" --entrypoint tar "$HA" -x -C /c

# Base config: sops-encrypted secrets (incl. a db_url, a URL and a nested
# service account), media_dirs pointing at a folder that isn't in git.
docker run --rm -i -v "$VOL:/config" --entrypoint bash "$IMG" -c '
  set -e
  cd /config
  age-keygen -o /tmp/key 2>/dev/null
  printf "creation_rules:\n  - age: %s\n" "$(age-keygen -y /tmp/key)" > .sops.yaml
  cat > secrets.yaml << EOF
echo_value: hello
recorder_db_url: "mysql://u:p@127.0.0.1/ha?charset=utf8mb4"
camera_url: "https://user:pass@cam.local/snap.jpg"
latitude: 55.6
service_account: {"type": "service_account", "client_email": "a@b.c", "private_key": "k"}
EOF
  sops encrypt secrets.yaml > secrets.sops.yaml && rm secrets.yaml
  cat > configuration.yaml << EOF
homeassistant:
  latitude: !secret latitude
  media_dirs:
    local: /config/media
recorder:
  db_url: !secret recorder_db_url
  purge_keep_days: 30
automation: !include automations.yaml
template:
  - sensor:
      - name: Echo
        state: !secret echo_value
EOF
  echo "[]" > automations.yaml
  echo 2026.12.1 > .HA_VERSION
  cp configuration.yaml /tmp/base.yaml; mkdir -p /config/.base && cp configuration.yaml automations.yaml /config/.base/
'

reset() { docker run --rm -v "$VOL:/config" --entrypoint sh "$HA" -c 'cp /config/.base/* /config/ && rm -rf /config/media /config/secrets.yaml'; }
edit() { docker run --rm -v "$VOL:/config" --entrypoint sh "$HA" -c "$1"; }
check() { # mirror of check-config/action.yml
  docker run --rm -e GITHUB_ACTIONS=true -e CONFIG_DIR=/config -v "$VOL:/config" -v "$CHECK:/ha-gitops-check:ro" \
    --entrypoint python "$HA" /ha-gitops-check/check.py 2>&1
}
expect() { # expect pass|fail <description> <grep pattern for the output>
  local want=$1 what=$2 pattern=${3:-} out rc=0
  out=$(check) || rc=$?
  if [[ $want == pass && $rc != 0 ]] || [[ $want == fail && $rc == 0 ]]; then
    echo "$out" | tail -25
    fail "$what (expected $want, exit code $rc)"
  fi
  if [[ -n $pattern ]] && ! grep -qE -- "$pattern" <<< "$out"; then
    echo "$out" | tail -25
    fail "$what (output lacks: $pattern)"
  fi
  pass "$what"
}

reset
expect pass "valid config with dummy secrets, db_url and media_dirs" "Result: 0 error"

reset; edit 'echo "- alias: [oops" > /config/automations.yaml'
expect fail "broken YAML fails" "::error::"

reset; edit 'printf -- "- id: x\n  alias: Bad\n  triggers: [{trigger: no_such_trigger}]\n  actions: []\n" > /config/automations.yaml'
expect fail "invalid automation fails" "::error::.*no_such_trigger"

reset; edit 'printf -- "- id: d\n  alias: Remote\n  triggers:\n" > /config/automations.yaml; for i in $(seq 1 12); do printf -- "    - {trigger: device, domain: mqtt, device_id: abc123, type: action, subtype: s$i}\n" >> /config/automations.yaml; done; echo "  actions: []" >> /config/automations.yaml'
expect pass "device automation (12 triggers, truncated errors) is only a notice" "::notice::1 automation/script error"

reset; edit 'printf -- "- id: m\n  alias: Mixed\n  triggers:\n    - {trigger: device, domain: mqtt, device_id: abc123, type: action, subtype: s}\n    - {trigger: no_such_trigger}\n  actions: []\n" > /config/automations.yaml'
expect fail "unknown device plus a real error still fails" "::error::.*Mixed"

reset; edit 'sed -i "s/purge_keep_days/purge_keep_dayz/" /config/configuration.yaml'
expect fail "invalid integration option fails (check_config only warns)" "::error::recorder:.*purge_keep_dayz"

reset; edit 'printf "not_installed_integration:\n" >> /config/configuration.yaml'
expect pass "missing (custom) integration is only a warning" "::warning::Integration error: not_installed_integration"

reset; edit 'mkdir -p /config/.github && printf "echo_value: from-override\n" > /config/.github/ci-secrets.yaml'
check > /dev/null
edit 'grep -q "echo_value: from-override" /config/secrets.yaml' && pass ".github/ci-secrets.yaml overrides a dummy value" || fail ".github/ci-secrets.yaml override"
