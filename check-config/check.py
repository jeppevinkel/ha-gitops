"""Check a Home Assistant config repo managed by ha-gitops, for CI.

Runs inside the Home Assistant image (see action.yml), on a checkout of the
config repo:

1. Writes secrets.yaml with typed dummy values for every key in
   secrets.sops.yaml (the real values are encrypted). Values in
   .github/ci-secrets.yaml override them.
2. Creates the folders named in homeassistant.media_dirs and
   allowlist_external_dirs, which are usually not in git.
3. Runs Home Assistant's own configuration check and judges the result:

   - fail: YAML/core errors, invalid integration options, and errors logged
     while validating automations and scripts (HA disables those at runtime).
   - notice only: automation/script errors that only say a device or entity
     doesn't exist. The registries live in .storage, which is not in git.
   - warning only: integrations that aren't found (custom integrations are
     often not in git), and other logged warnings.
"""

from __future__ import annotations

import logging
import os
import re
import sys
from pathlib import Path

import yaml

CONFIG = Path(os.environ.get("CONFIG_DIR", ".")).resolve()
IN_ACTIONS = os.environ.get("GITHUB_ACTIONS") == "true"

DISABLED = re.compile(r"has been disabled: (.*)", re.S)
REGISTRY = re.compile(r"^Unknown (device|entity) '[^']*'")
MORE = re.compile(r"^… and \d+ more errors?$")
NOT_FOUND = re.compile(r"^Integration error: \S+ - Integration '[^']+' not found")


# --- 1. dummy secrets --------------------------------------------------------
def dummy(name: str, value):
    if isinstance(value, dict):
        return {k: dummy(k, v) for k, v in value.items()}
    if isinstance(value, list):
        return [dummy(name, v) for v in value]
    match = re.search(r"type:(\w+)\]$", value) if isinstance(value, str) else None
    kind = match.group(1) if match else "str"
    if kind == "int":
        return 1
    if kind == "float":
        return 1.0
    if kind == "bool":
        return True
    if name.endswith("db_url"):
        return "sqlite:////tmp/ha-gitops-ci.db"
    if name.endswith("url"):
        return "https://ci.invalid"
    return "ci-dummy"


def load(path: Path) -> dict:
    if not path.exists():
        return {}
    with path.open(encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


def write_secrets() -> None:
    secrets = load(CONFIG / "secrets.sops.yaml")
    secrets.pop("sops", None)
    secrets = {k: dummy(k, v) for k, v in secrets.items()}
    secrets.update(load(CONFIG / ".github" / "ci-secrets.yaml"))
    with (CONFIG / "secrets.yaml").open("w", encoding="utf-8") as f:
        yaml.safe_dump(secrets, f, default_flow_style=False)


# --- 2. folders that are not in git ------------------------------------------
def create_folders() -> None:
    try:
        from homeassistant.util.yaml import Secrets, load_yaml_dict

        conf = load_yaml_dict(CONFIG / "configuration.yaml", Secrets(CONFIG))
    except Exception:  # the check below reports YAML problems itself
        return
    core = conf.get("homeassistant") or {}
    folders = list((core.get("media_dirs") or {}).values())
    folders += list(core.get("allowlist_external_dirs") or [])
    for folder in folders:
        if isinstance(folder, str):
            os.makedirs(folder, exist_ok=True)


# --- 3. check ----------------------------------------------------------------
class Collect(logging.Handler):
    def __init__(self) -> None:
        super().__init__(logging.WARNING)
        self.records: list[logging.LogRecord] = []

    def emit(self, record: logging.LogRecord) -> None:
        self.records.append(record)


def registry_only(message: str) -> bool:
    """True if every reason in an automation/script error is a registry lookup."""
    match = DISABLED.search(message)
    if not match:
        return False
    reasons = [line.strip() for line in match.group(1).splitlines() if line.strip()]
    return any(REGISTRY.match(r) for r in reasons) and all(
        REGISTRY.match(r) or MORE.match(r) for r in reasons
    )


def annotate(kind: str, text: str) -> None:
    first = text.strip().splitlines()[0] if text.strip() else text
    if IN_ACTIONS:
        print(f"::{kind}::{first[:1000]}")
    else:
        print(f"{kind.upper()}: {first}")


def main() -> int:
    from homeassistant.scripts.check_config import check

    write_secrets()
    create_folders()

    logging.basicConfig(level=logging.INFO, format="%(levelname)s:%(name)s:%(message)s")
    collect = Collect()
    logging.getLogger().addHandler(collect)

    print(f"Checking {CONFIG}")
    res = check(str(CONFIG))

    errors: list[str] = []
    warnings: list[str] = []
    notices = 0

    for domain, value in res["except"].items():
        errors.append(f"{domain}: {value[0] if isinstance(value, list) and value else value}")
    for domain, value in res["warn"].items():
        messages = value if domain == "General Warnings" else [value[0] if value else value]
        for message in messages:
            if domain == "General Warnings" and NOT_FOUND.match(str(message)):
                warnings.append(str(message))
            else:
                errors.append(f"{domain}: {message}")
    for record in collect.records:
        message = record.getMessage()
        if record.levelno >= logging.ERROR:
            if registry_only(message):
                notices += 1
            else:
                errors.append(message)
        else:
            warnings.append(message)

    print()
    for message in warnings:
        annotate("warning", message)
    if notices:
        annotate(
            "notice",
            f"{notices} automation/script error(s) only say a device or entity is unknown. "
            "The device and entity registries are not in git, so CI can't check these.",
        )
    for message in errors:
        annotate("error", message)

    print(
        f"\nResult: {len(errors)} error(s), {len(warnings)} warning(s), "
        f"{notices} unknown-device/entity notice(s)"
    )
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
