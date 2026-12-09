# Home Assistant config in git (ha-gitops)

[![Test and publish image](https://github.com/jeppevinkel/ha-gitops/actions/workflows/image.yaml/badge.svg)](https://github.com/jeppevinkel/ha-gitops/actions/workflows/image.yaml)

Image: `ghcr.io/jeppevinkel/ha-gitops` (linux/amd64, arm64, arm/v7)

A small sidecar container that keeps your Home Assistant `/config` in a git
repository and runs next to your existing `homeassistant` container:

```
 you / collaborators ──push──▶  GitHub repo  ◀──push── UI edits (auto-committed)
                                    │  poll every 60s
                                    ▼
                    ha-gitops sidecar (shares the hass-config volume)
                    1. pull new commits
                    2. decrypt secrets.sops.yaml -> secrets.yaml
                    3. ask HA to validate the config (HA's own check)
                         invalid -> roll back + notification in HA
                    4. reload_all, or restart if needed
```

* **Allow-list `.gitignore`**: only YAML config and known config folders go into git.
  `.storage/` (auth, registries), the database, logs and anything unexpected stay out.
* **Secrets**: `secrets.yaml` is never committed. It is stored as
  `secrets.sops.yaml`, encrypted with [sops](https://github.com/getsops/sops) +
  [age](https://github.com/FiloSottile/age). Keys stay readable, so diffs still
  show *which* secret changed. The host decrypts it automatically.
* **Safe deploys**: new commits are only applied after Home Assistant's own config
  check (`POST /api/config/core/check_config`) passes. That check only *warns*
  about invalid integration options (HA then doesn't set up the integration), so
  new warnings also reject a commit. Warnings that were already there before
  don't block. A rejected commit is rolled back on the host, you get a persistent
  notification in HA, and that commit is not retried. Push a fix and it is picked up.
* **Reload vs restart**: most changes go through `homeassistant.reload_all`.
  Changes to `configuration.yaml` or `custom_components/` trigger a restart.
  Commit message tags override this: `[restart]` forces a restart,
  `[skip reload]` skips reloading.
* **Two-way sync**: automations, scripts and scenes you edit in the UI are written
  to YAML by HA. The sidecar commits and pushes them (`Update from Home Assistant: automations.yaml`).
  Edits to `secrets.yaml` on the host are re-encrypted and pushed the same way.
* **Leak guard**: commits (bootstrap and auto-commits) are refused if a line looks like a
  plaintext secret: secret-looking keys (`password: hunter2`, `api_key: ...`) or
  credentials inside a URL (`db_url: mysql://user:pass@host/db`). Use `!secret`, or add
  `# gitops:allow` to a line that is a false positive. Run `ha-gitops scan` to check
  your config before bootstrapping.
* **CI**: the repo gets a small workflow that uses this repo's `check-config` action,
  pinned to the release that bootstrapped it and kept up to date by Dependabot
  (`.github/dependabot.yml`). It runs Home Assistant's own config check against
  `.HA_VERSION` with typed dummy secrets, and is stricter than HA's check:
  * **fails on:** YAML/core errors, invalid integration options (HA's check only
    *warns* about these), and errors logged while validating automations and scripts
    (HA only disables those at runtime).
  * **notices only:** automation/script errors that only say a device or entity is
    unknown. The device and entity registries live in `.storage`, which isn't in git.
  * **warnings only:** integrations that aren't found (custom integrations are often
    not in git) and other logged warnings, such as deprecated options.

## Layout

```
Dockerfile                    image (Alpine + git + sops + age + curl + jq)
ha-gitops                     the script (run | sync | keygen | bootstrap | restore | ...)
template/                     copied into /config on bootstrap (.gitignore, CI workflow, Dependabot)
check-config/                 GitHub Action used by config repos' CI workflow
docker-compose.example.yml    HA + ha-gitops service
test/e2e.sh                   end-to-end test against real HA 2026.12.0
test/ci-check.sh              tests the check-config action's rules
test/ci-fixture/              config the action is run against in this repo's CI
.github/workflows/image.yaml  runs the tests, then builds and pushes the image to GHCR
```

## Setup

On the Docker host, next to your compose file:

1. **Add the `ha-gitops` service** from [`docker-compose.example.yml`](docker-compose.example.yml)
   to your stack. Your `homeassistant` service is unchanged. Set `GIT_REMOTE` to your config repo.

2. **Create an empty private repo** on GitHub, e.g. `home-assistant-config`.
   Don't add a README, because bootstrap expects an empty repo.

3. **Generate keys**:
   ```sh
   docker compose pull ha-gitops
   docker compose run --rm ha-gitops keygen
   ```
   This creates `./ha-gitops-data/age.key` and `./ha-gitops-data/id_ed25519` and prints
   both public keys. Add the SSH public key as a **deploy key with write access**
   (repo → Settings → Deploy keys).
   **Back up `age.key`** (e.g. in a password manager). Without it the encrypted secrets can't be recovered.

4. **Create a long-lived access token** in HA (Profile → Security → Long-lived
   access tokens). It must belong to an admin user. Save it (the directory was
   created root-owned with mode 700 by `keygen`):
   ```sh
   sudo nano ha-gitops-data/ha_token
   ```

5. **Move secrets out of `configuration.yaml`** into `secrets.yaml`:
   ```yaml
   # configuration.yaml
   password: !secret mqtt_password
   # secrets.yaml
   mqtt_password: hunter2
   ```
   `!secret` always replaces the *whole* value, so values with embedded credentials
   move completely:
   ```yaml
   recorder:
     db_url: !secret recorder_db_url
   # secrets.yaml
   recorder_db_url: "mysql://user:pass@127.0.0.1/ha_db?charset=utf8mb4"
   ```
   Secret *files* pulled in with `!include` (e.g. a Google Assistant service account
   JSON) are not committed, because only YAML is on the allow-list. Paste their content into
   `secrets.yaml` as a value instead (JSON is valid YAML), and sops encrypts every field:
   ```yaml
   google_assistant:
     service_account: !secret google_service_account
   # secrets.yaml
   google_service_account: {"type": "service_account", "private_key": "-----BEGIN PRIVATE KEY-----\n...", ...}
   ```
   `!secret` only works in files Home Assistant itself loads. Config files of *other*
   programs that live in `/config` need that program's own mechanism. For example,
   `go2rtc.yaml` is read by go2rtc, which supports `password: ${GO2RTC_PASSWORD}`
   (from that process's environment). There, `!secret x` would silently become the
   literal password `x`. Alternatively, keep such a file out of git by adding
   `/go2rtc.yaml` to `.gitignore`.

   Check with `docker compose run --rm ha-gitops scan`. If you skip this, bootstrap lists
   the suspicious lines and refuses to commit.

6. **Preview**, which is read-only. Add `:ro` to the `/config` mount (or use `docker run`)
   if you want that guaranteed:
   ```sh
   docker compose run --rm ha-gitops preview
   ```
   This lists every file that would be committed and runs the plaintext-secret check.
   To change what's included, create `/config/.gitignore` first (start from the
   template, `/usr/share/ha-gitops/template/gitignore` in the image) and preview again.

7. **Import and push**:
   ```sh
   docker compose run --rm ha-gitops bootstrap
   ```
   All checks run before anything is written. If a later step fails (e.g. the deploy key
   has no write access), bootstrap removes everything it created, so `/config` is unchanged.

8. **Start the sidecar**:
   ```sh
   docker compose up -d ha-gitops
   docker compose logs -f ha-gitops
   ```

### Working from your own machine

Install `sops` and `age`, clone the repo, and edit as usual. To edit secrets:

```sh
sops secrets.sops.yaml          # opens decrypted in $EDITOR, re-encrypts on save
```

You need an age key that can decrypt the file. Either:
* **Simple**: copy the host's `age.key` to `~/.config/sops/age/keys.txt`.
* **Better** (one key per person/host): run `age-keygen -o ~/.config/sops/age/keys.txt`, add
  your public key to `.sops.yaml` (comma-separated after the host's key), push, then
  re-encrypt the data key on the host:
  `docker compose exec ha-gitops sh -c 'cd /config && sops updatekeys -y secrets.sops.yaml'`.
  The sidecar commits and pushes the result.

## Day to day

| What happens | Result |
|---|---|
| Push a change to `automations.yaml`, `scripts.yaml`, packages, … | Validated, then `reload_all` within ~60s |
| Push a change to `configuration.yaml` / `custom_components/` | Validated, then HA restarts |
| Commit message contains `[restart]` / `[skip reload]` | Forces restart / skips reload |
| Push a broken config | Not applied, host rolls back, notification in HA |
| Edit an automation in the HA UI | Committed and pushed by the sidecar |
| Both edited the same thing | Host pushes branch `ha-gitops/conflict` + notification. Merge it into `main` **with a merge commit**, or discard the host's side with `docker compose exec ha-gitops ha-gitops reset-to-remote` |
| Plaintext secret appears in a host-side change | Not committed, notification in HA |

Useful commands (`docker compose exec ha-gitops ha-gitops <cmd>`): `sync`,
`status`, `check`, `scan`, `reset-to-remote`, `encrypt-secrets`, `decrypt-secrets`.

### Rebuilding the host / disaster recovery

Restoring an HA backup brings back everything, including `.storage/`. If you only
need the YAML config on a fresh volume, restore `ha-gitops-data/` (age key, deploy key, token), then:

```sh
docker compose run --rm ha-gitops restore   # checks out the repo + decrypts secrets
docker compose restart homeassistant
```

## Configuration (environment variables)

| Variable | Default | |
|---|---|---|
| `GIT_REMOTE` | – | e.g. `git@github.com:you/home-assistant-config.git` |
| `GIT_BRANCH` | `main` | |
| `SYNC_INTERVAL` | `60` | seconds between polls |
| `HA_URL` | `http://127.0.0.1:8123` | the sidecar uses host networking like HA |
| `HA_TOKEN` / `HA_TOKEN_FILE` | `/gitops/ha_token` | admin long-lived token |
| `AUTO_COMMIT` | `true` | commit host/UI changes. If `false`, local changes block pulling (with a notification) |
| `AUTO_PUSH` | `true` | push those commits |
| `RESTART_REGEX` | `^(configuration\.yaml\|custom_components/)` | changed paths that need a restart |
| `IGNORE_REGEX` | `^(\.github/\|\.gitignore$\|\.sops\.yaml$\|\.HA_VERSION$\|README)` | changed paths that need no reload |

## Limitations / things to know

* **Not a backup of everything.** `.storage/` holds UI-configured integrations,
  devices/entities, users and UI-mode dashboards. These are deliberately not in git. Keep
  using HA backups for them. If you want dashboards in git, switch them to
  [YAML mode](https://www.home-assistant.io/dashboards/dashboards/#adding-yaml-dashboards).
* **Invalid individual automations** (e.g. an unknown trigger type) do not fail HA's
  config check. HA loads them as disabled and logs an error. The host-side check
  therefore lets them through. The CI check is stricter and fails on them (except
  errors that only say a device or entity is unknown), so use PRs if you want that
  safety net.
* HA rewrites `automations.yaml`/`scripts.yaml`/`scenes.yaml` in its own format
  (and drops comments) when you save in the UI. Put hand-written automations you want to keep
  formatted in a separate file/package, e.g. `automation manual: !include_dir_merge_list automations/`.
* `reload_all` only reloads integrations that support reloading. Adding a brand-new
  YAML integration in a package (not `configuration.yaml`) may need `[restart]`
  in the commit message.
* The CI check uses dummy secret values: typed from `secrets.sops.yaml`, with a SQLite
  URL for names ending in `db_url` and an `https://` URL for names ending in `url`. If an
  option needs another format, put an override in `.github/ci-secrets.yaml` (plain
  dummy values, committed).
* Custom integrations are not in git by default (reinstall them from the Marketplace,
  or legacy HACS on older HA versions). For a missing
  integration, HA's config check only prints a *warning*, so CI shows a warning and
  doesn't validate that integration's YAML (a misspelled integration name also just
  warns).
  To have CI check it, and to make the repo complete for a restore, version the
  integration: un-comment the `custom_components` lines in `.gitignore`, either for
  all integrations or only selected ones. Selecting is usually better, because some
  integrations ship thousands of files (e.g. `tuya_local` is ~13 MB). Marketplace
  installs and updates on the host are then auto-committed like any other change.
  Themes and `custom_templates` installed from the Marketplace are on the allow-list,
  so they are committed by default. Its dashboard plugins (`www/community/`) are not.
* The `ha-gitops-data/` directory contains the only keys to your secrets. Keep it out
  of any repo and back it up separately.

## Image tags

| Tag | Built from |
|---|---|
| `0.1.0`, `0.1`, `0`, `latest` | git tags `v*` (releases) |
| `main`, `sha-<commit>` | every push to `main` |

Pin a minor version (e.g. `:0.1`) in your stack. To release, push a tag like `v0.1.1`.
Every image is only published after the end-to-end tests pass in CI.

### Repos bootstrapped before v0.1.5

Those got a copy of the check script instead of the action. To switch, replace
`.github/workflows/check-config.yaml` and add `.github/dependabot.yml` with the files
from [`template/.github/`](template/.github) (set the `@…` ref to the release you
run), and delete `.github/scripts/stub_secrets.py`.

## Testing

```sh
test/e2e.sh        # real HA 2026.12.0 + sidecar + local git remote, ~2 min
test/ci-check.sh   # the check-config action's rules against valid/invalid configs
test/scan-check.sh # plaintext-secret scanner against known leaks / clean lines
```
