"""Print a secrets.yaml with dummy values for every key in secrets.sops.yaml.

sops keeps keys in plaintext and records each value's type (ENC[...,type:int]),
so the dummies have the right type. Values in .github/ci-secrets.yaml win.
"""

import os
import re
import sys

import yaml

ROOT = os.path.join(os.path.dirname(__file__), "..", "..")
DUMMIES = {"str": "ci-dummy", "int": 1, "float": 1.0, "bool": True}


def stub(value):
    if isinstance(value, dict):
        return {k: stub(v) for k, v in value.items()}
    if isinstance(value, list):
        return [stub(v) for v in value]
    if isinstance(value, str):
        match = re.search(r"type:(\w+)\]$", value)
        if match:
            return DUMMIES.get(match.group(1), "ci-dummy")
    return value


def load(name):
    path = os.path.join(ROOT, name)
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as f:
        return yaml.safe_load(f) or {}


secrets = load("secrets.sops.yaml")
secrets.pop("sops", None)
secrets = stub(secrets)
secrets.update(load(".github/ci-secrets.yaml"))
yaml.safe_dump(secrets, sys.stdout, default_flow_style=False)
