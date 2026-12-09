#!/usr/bin/env bash
# End-to-end test: real Home Assistant + ha-gitops sidecar + local git remote.
set -euo pipefail
cd "$(dirname "$0")"

DC="docker compose -f compose.test.yml"
HA_PUBLIC=${HA_PUBLIC:-http://docker:18123}
step() { printf '\n=== %s\n' "$*"; }
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*"; exit 1; }
sidecar() { $DC run --rm -T ha-gitops "$@" 2>&1; }
sidecar_sh() { $DC run --rm -T --entrypoint bash ha-gitops -c "$1" 2>&1; }
ws() { $DC run --rm -T workstation "set -euo pipefail; cd /work/repo; git pull -q --rebase; $1" 2>&1; }
api() { curl -sf -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' "$@"; }
state() { api "$HA_PUBLIC/api/states/$1" | jq -r .state 2> /dev/null || echo missing; }
expect_state() { # entity expected [timeout]
  local i
  for ((i = 0; i < ${3:-60}; i++)); do
    [[ $(state "$1") == "$2" ]] && { pass "$1 == $2"; return 0; }
    sleep 1
  done
  fail "$1 is '$(state "$1")', expected '$2'"
}
# must/must_fail run a command, store its output in $out and print it.
must() { out=$("$@") || { echo "$out"; fail "command failed: $*"; }; echo "$out"; }
must_fail() { if out=$("$@"); then echo "$out"; fail "expected failure: $*"; fi; echo "$out"; }
expect_name() { # entity expected-friendly-name [timeout]
  local i name
  for ((i = 0; i < ${3:-60}; i++)); do
    name=$(api "$HA_PUBLIC/api/states/$1" | jq -r .attributes.friendly_name 2> /dev/null || true)
    [[ $name == "$2" ]] && { pass "$1 is named '$2'"; return 0; }
    sleep 1
  done
  fail "$1 is named '$name', expected '$2'"
}
expect_in() { grep -qF -- "$2" <<< "$1" || { echo "$1"; fail "expected output to contain: $2"; }; pass "output contains: $2"; }

cleanup() { [[ ${KEEP:-0} == 1 ]] || $DC --profile tools down -v --remove-orphans > /dev/null 2>&1 || true; docker volume rm -f ha-gitops-test-restore > /dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
$DC --profile tools build -q

step "seed a pre-existing HA config (with a plaintext password in it)"
tar -C seed -c . | $DC run --rm -T --entrypoint tar ha-gitops -C /config -x
$DC up -d homeassistant
TOKEN=$(python3 onboard.py "$HA_PUBLIC")
echo "$TOKEN" | $DC run --rm -T --entrypoint sh ha-gitops -c 'mkdir -p /gitops && cat > /gitops/ha_token'
expect_state sensor.secret_echo hello-v1 120
sidecar_sh 'git init -q --bare -b main /remote/config.git'

step "keygen"
must sidecar keygen
expect_in "$out" "age public key"

UNTOUCHED='cd /config && for p in .git .gitignore .sops.yaml .github secrets.sops.yaml; do test ! -e $p || { echo "left behind: $p"; exit 1; }; done'
preview_ro() { docker run --rm -v ha-gitops-test_config:/config:ro -v ha-gitops-test_gitops:/gitops ha-gitops:test preview 2>&1; }

step "preview on a read-only mount lists files and finds the plaintext secret"
must_fail preview_ro
expect_in "$out" "  configuration.yaml"
expect_in "$out" "password: hunter2"
expect_in "$out" "secrets.sops.yaml"
grep -qx '  secrets.yaml' <<< "$out" && fail "secrets.yaml listed for commit"
pass "secrets.yaml not listed for commit"
sidecar_sh "$UNTOUCHED" && pass "preview changed nothing" || fail "preview changed nothing"

step "bootstrap refuses plaintext secrets and changes nothing"
must_fail sidecar bootstrap
expect_in "$out" "password: hunter2"
expect_in "$out" "Nothing was changed"
sidecar_sh "$UNTOUCHED" && pass "nothing left behind" || fail "nothing left behind"

step "move the password to secrets.yaml; preview is clean"
sidecar_sh 'sed -i "s/password: hunter2/password: !secret rest_password/" /config/configuration.yaml && echo "rest_password: hunter2" >> /config/secrets.yaml'
must preview_ro
expect_in "$out" "No plaintext secrets found."

step "push rejected by the remote -> bootstrap rolls everything back"
sidecar_sh 'git init -q --bare -b main /remote/reject.git && printf "#!/bin/sh\necho rejected by test hook >&2\nexit 1\n" > /remote/reject.git/hooks/pre-receive && chmod +x /remote/reject.git/hooks/pre-receive'
out=$($DC run --rm -T -e GIT_REMOTE=/remote/reject.git ha-gitops bootstrap 2>&1) && { echo "$out"; fail "bootstrap should fail on rejected push"; }
echo "$out"
expect_in "$out" "rejected by test hook"
expect_in "$out" "is unchanged"
sidecar_sh "$UNTOUCHED" && pass "rolled back completely" || fail "rolled back completely"

step "bootstrap"
must sidecar bootstrap
expect_in "$out" "bootstrap complete"
$DC run --rm -T workstation 'git clone -q /remote/config.git repo' > /dev/null 2>&1
files=$(ws 'git ls-files')
expect_in "$files" "secrets.sops.yaml"
expect_in "$files" ".github/workflows/check-config.yaml"
expect_in "$files" ".HA_VERSION"
grep -qE '^(secrets\.yaml|\.storage|home-assistant)' <<< "$files" && fail "sensitive/runtime files committed: $files"
pass "secrets.yaml, .storage, db, logs not committed"
ws 'git grep -q -e hello-v1 -e hunter2 $(git rev-list --all)' && fail "plaintext secret in git history"
pass "no plaintext secrets in git history"
wf=$(ws 'cat .github/workflows/check-config.yaml; ls .github')
expect_in "$wf" "uses: jeppevinkel/ha-gitops/check-config@main"
grep -q __HA_GITOPS_REF__ <<< "$wf" && fail "placeholder left in workflow"
expect_in "$wf" "dependabot.yml"

step "collaborator adds an automation -> pulled and reloaded"
ws 'cat > automations.yaml << EOF
- id: from_git
  alias: Test from git
  triggers: [{trigger: time, at: "03:00:00"}]
  actions: []
EOF
git commit -qam "Add automation from git" && git push -q'
must sidecar sync
expect_in "$out" "reload_all"
expect_state automation.test_from_git on

step "collaborator rotates a secret with sops -> decrypted on host"
ws 'sops set secrets.sops.yaml "[\"echo_value\"]" "\"hello-v2\"" && git commit -qam "Rotate echo secret" && git push -q'
must sidecar sync
expect_state sensor.secret_echo hello-v2

step "broken YAML is rejected and rolled back"
ws 'echo "- id: broken
  alias: [unclosed" >> automations.yaml && git commit -qam "Broken automation" && git push -q'
must_fail sidecar sync
expect_in "$out" "configuration check FAILED"
sidecar_sh 'grep -q unclosed /config/automations.yaml' && fail "broken file left on host"
pass "host files rolled back"
must sidecar sync
grep -q "configuration check" <<< "$out" && fail "rejected revision re-checked"
pass "rejected revision not retried"

step "fix pushed -> host catches up (content equals what it already runs, so no reload)"
ws 'git revert --no-edit HEAD >/dev/null && git push -q'
must sidecar sync
expect_in "$out" "no changes that affect Home Assistant"
sidecar_sh 'cd /config && test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)" && test ! -f .git/ha-gitops/bad_rev' && pass "host in sync, rejection cleared" || fail "host in sync, rejection cleared"

step "automation created in the UI -> committed and pushed"
api -X POST "$HA_PUBLIC/api/config/automation/config/from_ui" \
  -d '{"alias":"Made in UI","triggers":[{"trigger":"time","at":"04:00:00"}],"actions":[]}' > /dev/null
expect_state automation.made_in_ui on
must sidecar sync
expect_in "$out" "committed local changes: automations.yaml"
log=$(ws 'git log --format="%an: %s" -1; grep -c "Made in UI" automations.yaml')
expect_in "$log" "Home Assistant: Update from Home Assistant: automations.yaml"

step "secrets.yaml edited on the host -> re-encrypted and pushed"
sidecar_sh 'sed -i "s/hello-v2/hello-v3/" /config/secrets.yaml'
must sidecar sync
expect_in "$out" "encrypted secrets.yaml -> secrets.sops.yaml"
val=$(ws 'sops decrypt --extract "[\"echo_value\"]" secrets.sops.yaml')
expect_in "$val" "hello-v3"

step "plaintext secret added on the host is not auto-committed"
sidecar_sh 'mkdir -p /config/packages && printf "x:\n  api_key: abc123\n" > /config/packages/leak.yaml'
must_fail sidecar sync
expect_in "$out" "possible plaintext secrets"
ws 'test ! -e packages/leak.yaml' && pass "leak not pushed" || fail "leak not pushed"
sidecar_sh 'rm -r /config/packages'

step "conflicting edits on host and remote -> conflict branch"
ws 'sed -i "s/alias: Test from git/alias: Renamed in git/" automations.yaml && git commit -qam "Rename in git" && git push -q'
api -X POST "$HA_PUBLIC/api/config/automation/config/from_git" \
  -d '{"alias":"Renamed in UI","triggers":[{"trigger":"time","at":"03:00:00"}],"actions":[]}' > /dev/null
must_fail sidecar sync
expect_in "$out" "merge conflict"
ws 'git fetch -q origin && { git merge -q origin/ha-gitops/conflict 2>/dev/null || true; }
    # resolve: take the UI rename
    git checkout --theirs automations.yaml && git add automations.yaml && git commit -qm "Merge host changes" && git push -q'
must sidecar sync
expect_name automation.test_from_git "Renamed in UI"
sidecar_sh 'cd /config && test "$(git rev-parse HEAD)" = "$(git rev-parse origin/main)"' && pass "host in sync after merge" || fail "host in sync after merge"

step "configuration.yaml change -> restart"
ws 'printf "input_boolean:\n  from_git:\n    name: From git\n" >> configuration.yaml && git commit -qam "Add input_boolean" && git push -q'
must sidecar sync
expect_in "$out" "restarting Home Assistant"
sleep 10
expect_state input_boolean.from_git off 180

step "a warning that already exists on the host doesn't block unrelated commits"
sidecar_sh 'printf "not_installed_integration:\n" >> /config/configuration.yaml'
must sidecar sync
expect_in "$out" "committed local changes: configuration.yaml"
ws 'sed -i "s/alias: Renamed in UI/alias: Renamed again/" automations.yaml && git commit -qam "Rename automation again" && git push -q'
must sidecar sync
expect_in "$out" "reload_all"
expect_name automation.test_from_git "Renamed again"

step "invalid integration option (HA only warns) is rejected"
ws 'printf "logger:\n  defualt: info\n" >> configuration.yaml && git commit -qam "Typo in logger option" && git push -q'
must_fail sidecar sync
expect_in "$out" "defualt"
sidecar_sh 'grep -q defualt /config/configuration.yaml' && fail "typo left on host"
pass "host rolled back"

step "fix both -> applied"
ws 'sed -i "/^logger:/,\$d; /^not_installed_integration:/d" configuration.yaml && git commit -qam "Remove typo and unknown integration" && git push -q'
must sidecar sync
expect_in "$out" "restarting Home Assistant"
sleep 10
expect_state input_boolean.from_git off 180

step "missing /gitops files (late-mounted disk) -> wait, don't reject"
ws 'sops set secrets.sops.yaml "[\"echo_value\"]" "\"hello-v4\"" && git commit -qam "Rotate echo secret again" && git push -q'
sidecar_sh 'mv /gitops/age.key /gitops/age.key.away'
must sidecar sync
expect_in "$out" "waiting for /gitops/age.key"
sidecar_sh 'cd /config && test "$(git rev-parse HEAD)" != "$(git ls-remote origin main | cut -f1)" && test ! -f .git/ha-gitops/bad_rev' && pass "commit not applied and not rejected" || fail "commit not applied and not rejected"
sidecar_sh 'mv /gitops/age.key.away /gitops/age.key'
must sidecar sync
expect_state sensor.secret_echo hello-v4

step "background loop picks up a push by itself"
$DC up -d ha-gitops
ws 'sed -i "s/alias: Made in UI/alias: Made in UI v2/" automations.yaml && git commit -qam "Rename UI automation" && git push -q'
expect_name automation.made_in_ui "Made in UI v2" 60
$DC logs ha-gitops | tail -5
$DC stop ha-gitops

step "restore onto a fresh host"
out=$($DC run --rm -T -e CONFIG_DIR=/restore -v ha-gitops-test-restore:/restore ha-gitops restore 2>&1)
echo "$out"
r=$($DC run --rm -T --entrypoint sh -v ha-gitops-test-restore:/restore ha-gitops -c 'ls -A /restore; grep echo_value /restore/secrets.yaml')
expect_in "$r" "configuration.yaml"
expect_in "$r" "echo_value: hello-v4"

echo
echo "ALL TESTS PASSED"
