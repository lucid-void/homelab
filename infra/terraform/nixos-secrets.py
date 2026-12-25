#!/usr/bin/env python3
"""Put a NixOS VM secret in secrets.sops.tfvars. Plain text stays in memory (tmpfs for ssh-keygen).

Usage: nixos-secrets.py host-key <host> | deploy-key | machine-id <host>
"""
import getpass
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
from pathlib import Path

FILE = Path(__file__).resolve().parent / "secrets.sops.tfvars"
SECRETS = "nixos_secrets"
DEPLOY_PUBLIC_KEY = "nixos_deploy_public_key"
os.environ.setdefault("SOPS_AGE_KEY_FILE", str(FILE.parents[2] / "recovery.key"))


def sops(*args, stdin=None):
    done = subprocess.run(["sops", *args], input=stdin, stdout=subprocess.PIPE, cwd=FILE.parent)
    if done.returncode != 0:
        sys.exit(f"sops {args[0]} failed. Nothing was changed.")
    return done.stdout


def decrypt(path):
    return sops("decrypt", "--input-type", "binary", "--output-type", "binary", str(path)).decode()


def read_value(text, name, default):
    lines = re.findall(rf"^{name}\s*=\s*(.*)$", text, re.M)
    if not lines:
        return default
    try:
        (line,) = lines
        return json.loads(line)
    except ValueError:
        sys.exit(f"{name} in {FILE.name} is not one line of JSON. Nothing was changed.")


def write_value(text, name, value):
    line = f"{name} = {json.dumps(value)}"
    text, count = re.subn(rf"^{name}\s*=.*$", lambda _: line, text, flags=re.M)
    return text if count else f"{text.rstrip()}\n\n{line}\n"


def save(text):
    encrypted = sops(
        "encrypt", "--filename-override", str(FILE), "--input-type", "binary", "--output-type", "json",
        "/dev/stdin", stdin=text.encode(),
    )
    fd, tmp = tempfile.mkstemp(dir=FILE.parent, prefix=".secrets-", suffix=".sops.tfvars")
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(encrypted)
        if decrypt(tmp) != text:
            sys.exit("The new file does not decrypt to the same text. Nothing was changed.")
        os.chmod(tmp, FILE.stat().st_mode & 0o777)
        os.replace(tmp, FILE)
    finally:
        Path(tmp).unlink(missing_ok=True)


def new_key(comment):
    if subprocess.run(["stat", "-f", "-c", "%T", "/dev/shm"], capture_output=True, text=True).stdout.strip() != "tmpfs":
        sys.exit("/dev/shm is not in memory. Nothing was changed.")
    with tempfile.TemporaryDirectory(dir="/dev/shm", prefix="nixos-key-") as tmp:
        key = Path(tmp) / "key"
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", comment, "-f", str(key)], check=True)
        public = " ".join(key.with_suffix(".pub").read_text().split()[:2])
        return key.read_text(), public


def main(args):
    match args:
        case ["host-key" | "machine-id" as kind, host] if re.fullmatch(r"[a-z][a-z0-9-]*", host):
            section = {"host-key": "host_keys", "machine-id": "machine_ids"}[kind]
        case ["deploy-key"]:
            kind, host, section = "deploy-key", None, "deploy_key"
        case _:
            sys.exit(__doc__)

    text = decrypt(FILE)
    secrets = read_value(text, SECRETS, {})
    current = secrets.get(section)
    if current.get(host) if host and current else current:
        sys.exit(f"There already is a {kind}{f' for {host}' if host else ''}. Nothing was changed. "
                 "To replace it, first remove it with `just edit-tf-secrets`.")

    public = None
    if kind == "host-key":
        private, public = new_key(host)
        secrets.setdefault(section, {})[host] = private
    elif kind == "deploy-key":
        secrets[section], public = new_key("nixos-deploy")
        text = write_value(text, DEPLOY_PUBLIC_KEY, public)
    else:
        value = getpass.getpass(f"Machine ID of {host} (not shown): ") if sys.stdin.isatty() else sys.stdin.read()
        value = value.strip()
        if not re.fullmatch(r"[0-9a-f]{32}", value):
            sys.exit("A machine ID is 32 hexadecimal digits. Nothing was changed.")
        secrets.setdefault(section, {})[host] = value

    save(write_value(text, SECRETS, secrets))
    print(public or f"Saved the machine ID of {host}.")


if __name__ == "__main__":
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, lambda *_: sys.exit(1))
    try:
        main(sys.argv[1:])
    except KeyboardInterrupt:
        sys.exit("Stopped. Nothing was changed.")
