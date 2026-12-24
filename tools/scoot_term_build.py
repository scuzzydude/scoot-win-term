#!/usr/bin/env python3
"""Build the scoot-term kit on samiam (spec docs/SPEC_scoot-term_v1.md, section 6.4).

Reads the private site file, writes site.enc (format SCT1, see src/modules/SiteCrypto.psm1)
and scoot-term_v<N>.zip, and prints the zip's SHA-256. The password is read with getpass
(or from a mode-600 file given by --password-file) and is never echoed or written.

Every build is a new integer version. An existing version is never overwritten.
"""
import argparse
import datetime
import getpass
import hashlib
import hmac
import io
import json
import os
import re
import secrets
import stat
import struct
import subprocess
import sys
import zipfile

from cryptography.hazmat.primitives import padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MAGIC = b"SCT1"
ITERATIONS = 600_000
MIN_PASSWORD = 12


# ---------------------------------------------------------------- crypto (SCT1)

def _keys(password: bytes, salt: bytes, iterations: int):
    master = hashlib.pbkdf2_hmac("sha256", password, salt, iterations, 32)
    enc = hmac.new(master, b"scoot-term enc", hashlib.sha256).digest()
    mac = hmac.new(master, b"scoot-term mac", hashlib.sha256).digest()
    return enc, mac


def seal(plain: bytes, password: bytes, iterations: int = ITERATIONS) -> bytes:
    salt, iv = secrets.token_bytes(16), secrets.token_bytes(16)
    enc, mac = _keys(password, salt, iterations)
    padder = padding.PKCS7(128).padder()
    padded = padder.update(plain) + padder.finalize()
    e = Cipher(algorithms.AES(enc), modes.CBC(iv)).encryptor()
    ct = e.update(padded) + e.finalize()
    body = MAGIC + struct.pack(">I", iterations) + salt + iv + ct
    return body + hmac.new(mac, body, hashlib.sha256).digest()


def unseal(blob: bytes, password: bytes) -> bytes:
    if blob[:4] != MAGIC:
        raise ValueError("not an SCT1 file")
    (iterations,) = struct.unpack(">I", blob[4:8])
    salt, iv, ct, tag = blob[8:24], blob[24:40], blob[40:-32], blob[-32:]
    enc, mac = _keys(password, salt, iterations)
    if not hmac.compare_digest(hmac.new(mac, blob[:-32], hashlib.sha256).digest(), tag):
        raise ValueError("wrong password or damaged file")
    d = Cipher(algorithms.AES(enc), modes.CBC(iv)).decryptor()
    padded = d.update(ct) + d.finalize()
    u = padding.PKCS7(128).unpadder()
    return u.update(padded) + u.finalize()


# ---------------------------------------------------------------- site file

def parse_site(path: str) -> dict:
    """Sections: [host <alias>], [travel-key <id>], [terminal]. key = value lines;
    hostkey and ssh may repeat."""
    st = os.stat(path)
    if st.st_mode & (stat.S_IRWXG | stat.S_IRWXO):
        sys.exit(f"Refusing: {path} is readable by others. chmod 600 it.")
    hosts, keys, terminal, cur = [], [], {}, None
    with open(path, encoding="utf-8") as f:
        for n, raw in enumerate(f, 1):
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line == "[terminal]":
                cur = terminal
                continue
            m = re.fullmatch(r"\[(host|travel-key)\s+([A-Za-z0-9._-]+)\]", line)
            if m:
                cur = {"alias": m.group(2), "hostkeys": []} if m.group(1) == "host" else {"id": m.group(2)}
                (hosts if m.group(1) == "host" else keys).append(cur)
                continue
            if cur is None or "=" not in line:
                sys.exit(f"{path}:{n}: expected [section] or key = value")
            k, v = (s.strip() for s in line.split("=", 1))
            if k in ("hostkey", "ssh"):
                cur.setdefault(k + "s", []).append(v)
            else:
                cur[k] = v
    for h in hosts:
        for req in ("hostname", "user"):
            if not h.get(req) or "CHANGE_ME" in h.get(req, ""):
                sys.exit(f"Site file: host '{h['alias']}' has no real '{req}' yet.")
    return {"hosts": hosts, "keys": keys, "terminal": terminal}


def strip_jsonc(text: str) -> str:
    """Windows Terminal's settings.json allows // and /* */ comments and trailing commas."""
    out, i, n, in_str = [], 0, len(text), False
    while i < n:
        c = text[i]
        if in_str:
            out.append(c)
            if c == "\\":
                out.append(text[i + 1]); i += 2; continue
            if c == '"':
                in_str = False
            i += 1
        elif c == '"':
            in_str = True; out.append(c); i += 1
        elif text.startswith("//", i):
            while i < n and text[i] != "\n":
                i += 1
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(c); i += 1
    text, out, in_str = "".join(out), [], False  # second pass: drop trailing commas outside strings
    for i, c in enumerate(text):
        if in_str:
            if c == '"' and not _escaped(text, i):
                in_str = False
        elif c == '"':
            in_str = True
        elif c == "," and text[i + 1:].lstrip()[:1] in ("}", "]"):
            continue
        out.append(c)
    return "".join(out)


def _escaped(text: str, i: int) -> bool:
    n = 0
    while i - 1 - n >= 0 and text[i - 1 - n] == "\\":
        n += 1
    return n % 2 == 1


# Top-level Windows Terminal settings that are machine-specific and are not carried.
WT_SKIP = {"$schema", "$help", "profiles", "schemes", "actions", "keybindings", "defaultProfile",
           "newTabMenu", "startupActions", "initialPosition", "themes"}


def load_wt_settings(terminal: dict):
    """The desktop's Windows Terminal settings (optional): schemes, actions, key bindings,
    profile defaults and global settings. Desktop profiles themselves are not carried:
    their GUIDs and paths belong to the desktop."""
    path = os.path.expanduser(terminal.get("settings", ""))
    frag = os.path.expanduser(terminal.get("putty_fragment", ""))
    d = {}
    if path and os.path.isfile(path):
        with open(path, encoding="utf-8-sig") as f:
            d = json.loads(strip_jsonc(f.read()))
    elif path:
        print(f"Note: no desktop Terminal settings at {path}; building without them.")
    if frag and os.path.isfile(frag):
        # The PuTTY conversion's colour schemes live in its fragment, not in settings.json.
        with open(frag, encoding="utf-8-sig") as f:
            fs = json.loads(strip_jsonc(f.read())).get("schemes", [])
        names = {x.get("name") for x in d.get("schemes", [])}
        d.setdefault("schemes", []).extend(x for x in fs if x.get("name") not in names)
        print(f"PuTTY     {len(fs)} colour schemes from {frag}")
    elif frag:
        print(f"Note: no PuTTY fragment at {frag}; building without its colour schemes.")
    if not d:
        return None
    profiles = d.get("profiles", {})
    defaults = profiles.get("defaults", {}) if isinstance(profiles, dict) else {}
    wt = {
        "schemes": d.get("schemes", []),
        "actions": d.get("actions", []),
        "keybindings": d.get("keybindings", []),
        "defaults": defaults,
        "globals": {k: v for k, v in d.items() if k not in WT_SKIP},
        "themes": d.get("themes", []),
    }
    print(f"Terminal  {len(wt['schemes'])} schemes, {len(wt['actions'])} actions, "
          f"{len(wt['keybindings'])} key bindings, {len(wt['defaults'])} profile defaults, "
          f"{len(wt['globals'])} global settings from {path}")
    return wt


def build_payload(site: dict, version: int, commit: str) -> dict:
    # Tab name, colour and icon default to the repo's hosts.conf (name|alias|color|icon), the
    # same list the desktop uses, so colour changes there reach the kit.
    conf = {}
    with open(os.path.join(REPO, "src", "hosts.conf"), encoding="utf-8") as f:
        for line in f:
            t = line.strip()
            if t and not t.startswith("#"):
                fl = [x.strip() for x in t.split("|")] + ["", "", ""]
                conf.setdefault(fl[1] or fl[0], {"name": fl[0], "color": fl[2], "icon": fl[3]})
    hosts = []
    for h in site["hosts"]:
        for k, v in conf.get(h["alias"], {}).items():
            h.setdefault(k, v)
        hosts.append({
            "alias": h["alias"],
            "hostname": h["hostname"],
            "port": int(h.get("port", 22)),
            "user": h["user"],
            "purpose": h.get("purpose", h["alias"]),
            "name": h.get("name", h["alias"]),
            "color": h.get("color", ""),
            "icon": h.get("icon", ""),
            "hostkeys": h.get("hostkeys", []),
            "proxyjump": h.get("proxyjump", ""),
            "ssh": h.get("sshs", []),
        })
    keys, purposes = [], {}
    for k in site["keys"]:
        kf = os.path.expanduser(k.get("file", ""))
        if not os.path.isfile(kf):
            sys.exit(f"Travel key '{k['id']}': file not found (see tools/new-travel-key.sh).")
        if os.stat(kf).st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            sys.exit(f"Travel key '{k['id']}': key file is readable by others. chmod 600 it.")
        with open(kf, encoding="ascii") as f:
            private = f.read()
        if "ENCRYPTED" in private and "OPENSSH" not in private:
            sys.exit(f"Travel key '{k['id']}': unsupported key format.")
        with open(kf + ".pub", encoding="ascii") as f:
            public = f.read().strip()
        keys.append({"id": k["id"], "private": private, "public": public})
        for p in k.get("purposes", "").split():
            purposes.setdefault(p, {})["carried"] = k["id"]
    return {
        "format": 1,
        "kit_version": version,
        "built": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "commit": commit,
        "hosts": hosts,
        "keys": keys,
        "purposes": purposes,
        "wt": load_wt_settings(site.get("terminal", {})),
    }


# ---------------------------------------------------------------- kit zip

def git(*args) -> str:
    return subprocess.run(["git", "-C", REPO, *args], check=True, capture_output=True, text=True).stdout


def kit_files(include_untracked: bool):
    """Files under src/ that the kit needs (not dev-only scripts). Tracked only, unless a
    --allow-dirty test build also wants untracked ones."""
    skip = re.compile(r"^src/(_verify_.*|logo/(stevelogo.*|thumbnail_.*))$")
    extra = ["--others", "--exclude-standard"] if include_untracked else []
    return [p for p in git("ls-files", "--cached", *extra, "src").splitlines() if not skip.match(p)]


LAUNCHER = (
    "@echo off\r\n"
    "rem scoot-term launcher: runs the kit script with this process's execution policy relaxed.\r\n"
    "rem Arguments pass through, e.g.  scoot-term.cmd -Mode Guest   or   scoot-term.cmd -Uninstall\r\n"
    "powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"%~dp0src\\scoot-term.ps1\" %*\r\n"
    "rem Double-clicked (no arguments): keep the window open so the receipt can be read.\r\n"
    "if \"%~1\"==\"\" pause\r\n"
)


def next_version(root: str) -> int:
    """Highest kit version found in root or in its vN/ folders, plus one."""
    seen = []
    for dirpath, dirs, files in os.walk(root):
        if dirpath != root and not re.fullmatch(r"v\d+", os.path.basename(dirpath)):
            dirs[:] = []
            continue
        seen += [int(m.group(1)) for f in files if (m := re.fullmatch(r"scoot-term_v(\d+)\.zip", f))]
        seen += [int(d[1:]) for d in dirs if re.fullmatch(r"v\d+", d)]
    return max(seen, default=0) + 1


def read_password(args) -> bytes:
    if args.password_file:
        if os.stat(args.password_file).st_mode & (stat.S_IRWXG | stat.S_IRWXO):
            sys.exit("Refusing: the password file is readable by others.")
        with open(args.password_file, encoding="utf-8") as f:
            pw = f.readline().rstrip("\r\n")
    else:
        pw = getpass.getpass("Kit password: ")
        if getpass.getpass("Again: ") != pw:
            sys.exit("Passwords differ. Nothing built.")
    if len(pw) < MIN_PASSWORD:
        sys.exit(f"Password must be at least {MIN_PASSWORD} characters. Nothing built.")
    return pw.encode("utf-8")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--site", default=os.path.expanduser("~/.config/scoot-term/site.conf"))
    ap.add_argument("--out", default=os.path.expanduser("~/RIM/outbox/scoot-term"),
                    help="output root (outside the repo); kit N goes to <out>/vN/scoot-term_vN.zip. "
                         "Default ~/RIM/outbox/scoot-term (the exchange outbox)")
    ap.add_argument("--dist", help="flat output folder instead of <out>/vN/ (test builds)")
    ap.add_argument("--password-file", help="mode-600 file whose first line is the password")
    ap.add_argument("--allow-dirty", action="store_true", help="build even if src/ has uncommitted changes")
    args = ap.parse_args()

    if git("status", "--porcelain", "--", "src", "tools").strip() and not args.allow_dirty:
        sys.exit("src/ or tools/ has uncommitted changes. Commit first (or --allow-dirty for a test build).")
    commit = git("rev-parse", "--short", "HEAD").strip()

    root = args.dist or args.out
    os.makedirs(root, mode=0o700, exist_ok=True)
    version = next_version(root)
    outdir = args.dist or os.path.join(root, f"v{version}")
    os.makedirs(outdir, mode=0o700, exist_ok=True)
    zip_name = f"scoot-term_v{version}.zip"
    zip_path = os.path.join(outdir, zip_name)

    site = parse_site(args.site)
    payload = build_payload(site, version, commit)
    password = read_password(args)
    plain = json.dumps(payload, indent=1).encode("utf-8")
    blob = seal(plain, password)
    if unseal(blob, password) != plain:  # self-check before anything is written
        sys.exit("Self-check failed: site.enc does not decrypt. Nothing built.")
    del password, plain

    top = f"scoot-term_v{version}/"
    readme = open(os.path.join(REPO, "docs", "scoot-term_README.txt"), encoding="utf-8").read()
    version_txt = f"scoot-term kit v{version}\r\nbuilt {payload['built']}\r\nsource commit {commit}\r\n"
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(top + "scoot-term.cmd", LAUNCHER)
        z.writestr(top + "README.txt", readme.replace("\n", "\r\n"))
        z.writestr(top + "VERSION.txt", version_txt)
        z.writestr(top + "site.enc", blob)
        for rel in kit_files(args.allow_dirty):
            z.write(os.path.join(REPO, rel), top + rel)

    # Exclusive create: never overwrite a version, even in a race.
    with open(zip_path, "xb") as f:
        f.write(buf.getvalue())
    os.chmod(zip_path, 0o600)
    digest = hashlib.sha256(buf.getvalue()).hexdigest()
    with open(zip_path + ".sha256", "x", encoding="ascii") as f:
        f.write(f"{digest}  {zip_name}\n")

    print(f"Built   {zip_path}")
    print(f"Hosts   {', '.join(h['alias'] for h in payload['hosts'])}")
    carried = ", ".join(p + "->" + v["carried"] for p, v in payload["purposes"].items()) or "none"
    print(f"Carried {carried}")
    print(f"SHA-256 {digest}")


if __name__ == "__main__":
    main()
