_Version: v1 | 2026-12-20 14:02 CT (§3 decision added 2026-12-21 by scoot-term) | Draft spec for the `scoot-term` agent on samiam. Nothing here is built yet. Written by the BigMo session at Brandon's direction. Public repo: this file names no host address, user name or key, and must never._

# scoot-term: Brandon's environment on any Windows machine

## 1. What Brandon asked for

Brandon, 2026-12-20, verbatim:

> "For laptop -- any laptop - I want a PW protected zip I can download from dreamlab to brring up my basic evironemetn in any windows, etierhe trusted or as a guest (so everyting locked down for one time use), call this scoot-term -- and eventually. So keep my keys specifically abustract."

So, in this spec's terms:
- One download, **password protected**, from the **edge** host (BigMo's `dreamlab`; RIM v0.10 §12).
- It brings up his **basic environment** on **any Windows** machine: terminal profiles, SSH host entries, and the `scoot-win-term` scripts.
- **Two modes:**
  - **trusted:** install and keep;
  - **guest:** locked down, one-time use, leaves nothing behind.
- **Keys are abstract.** The kit never names or embeds a specific key file. It asks a *key provider* (§4).

## 2. Where it is built and served

- **Built in the lab** (samiam), by the `scoot-term` agent, from this repo plus a **private site file**. The site file holds host aliases, addresses, ports and user names. It lives outside the repo on samiam, and is never committed.
- **Published to the edge** (dreamlab) over the private tunnel, at an unlisted HTTPS path with no directory listing.
- **Every build is a new integer version:** `scoot-term_v1.zip`, `_v2`, and so on. A published version is never overwritten.
- **Each build gets a SHA-256 checksum.** The checksum is given to Brandon out of band (chat, SMS), so he can check the download before typing the password into anything.

## 3. Password protection: what "PW protected" has to mean on Windows

Windows' built-in zip support opens only the legacy *ZipCrypto* encryption. That is weak and quickly cracked. Real encryption (AES-256 zip, or 7z) needs 7-Zip, which a guest machine may not have.

**Default: two layers.**
- **The outer zip is plain.** It contains `scoot-term.ps1`, a README and the public scripts. Nothing secret is in it.
- **Everything private is in `site.enc`:**
  - the host list;
  - any carried key material;
  - the `ssh_config` template.

  `site.enc` is AES-256, with the key derived from Brandon's password (PBKDF2-SHA256, at least 600k iterations, random salt). It is decrypted in memory by `scoot-term.ps1` using .NET, so no extra tools are needed on the machine.
- **A wrong password** fails cleanly, with no partial output.

**Alternative, if Brandon prefers a single "zip with a password":** an AES-256 zip, which needs 7-Zip on every machine. Ask him; the default stands until he answers.

**Decided 2026-12-21 (Brandon, through the Coach's brief): the default.** Plain outer zip, AES-256 `site.enc` inside, no 7-Zip. As built: format `SCT1`, AES-256-CBC with HMAC-SHA256 (encrypt-then-MAC; .NET Framework has no AES-GCM), keys from PBKDF2-SHA256 at 600,000 iterations. Layout in `src/modules/SiteCrypto.psm1`.

## 4. Keys: the provider interface

The kit asks for a key by **purpose** (`samiam`, `dreamlab`, ...), never by file name. Each provider below is selected in the site file or at the prompt:

| Provider | Mode | How it works | Status |
|---|---|---|---|
| `generate-register` | trusted | Makes a new ed25519 key on this machine, prints the public half, and waits while Brandon (or a session on the host) adds it. Revoked by deleting one line. | v1 |
| `carried` | guest, trusted | A dedicated **travel key**, stored encrypted inside `site.enc`. It is never one of his everyday keys, so it can be revoked on its own. It is written only to the session folder, with an ACL for the current user, and wiped at the end. | v1 |
| `certificate` | guest, trusted | The host signs a short-lived SSH certificate (for example, valid 8 h) for a key made on the spot. Nothing long-lived ever touches the guest machine. | later |
| `staking` | guest, trusted | Approval through BigMo by staking, the planned Scoot login rework. | eventually |

**Every key the kit installs gets a comment** naming the machine and date (`scoot-term:<machine>:<date>`). That way the hosts' `authorized_keys` show which device each key belongs to.

## 5. The two modes

### Trusted (install and keep)
- **Scripts:** installs `scoot-win-term` to `%LOCALAPPDATA%\scoot-term\` (or `C:\source\scoot-win-term` if it exists already).
- **SSH config:** writes SSH host entries into `~/.ssh/config` inside a **managed block** (`# >>> scoot-term >>>` … `# <<< scoot-term <<<`). Re-running replaces only that block.
- **Keys:** uses `generate-register` by default.
- **Terminal profiles:** runs `New-SshHostProfiles.ps1`, which builds the Windows Terminal dropdown; hosts this machine has no SSH entry for are skipped.
- **`-Uninstall`:** removes the managed block, the fragment files and the install folder. It lists the keys it created, so Brandon can revoke them on the hosts.

### Guest (locked down, one-time)
- **One temporary folder:** everything lives under a new folder in `%TEMP%`. Its ACL allows only the current user.
- **SSH:** runs with `-F <session>\ssh_config`, `UserKnownHostsFile=<session>\known_hosts` and `IdentitiesOnly=yes`. It never reads or writes `~/.ssh`.
- **Nothing persistent:**
  - no Windows Terminal fragment;
  - no User environment variables;
  - no registry writes;
  - no saved credentials;
  - no agent forwarding.

  Tabs are opened with `wt.exe new-tab` (or plain PowerShell `ssh`) pointing at the session folder.
- **On exit, or on Ctrl+C:**
  - overwrites and deletes the key file;
  - deletes the session folder;
  - prints a short receipt of what was removed.
- **A cleanup that fails** (a file is locked) says so plainly. It also tells Brandon to revoke the travel key from a trusted machine.
- **What guest mode cannot protect against:** a compromised machine, such as a keylogger capturing the kit password. That is why the carried key is a revocable travel key, and why certificates are the planned replacement. Say this in the README.

## 6. Deliverables for the agent, in order

1. `docs/SPEC_scoot-term_v1.md` (this file), reviewed with Brandon. Settle the §3 choice.
2. `src/scoot-term.ps1`: the entry point, with `-Mode Trusted|Guest`, `-Uninstall` and `-WhatIf`.
3. `src/modules/KeyProvider.psm1`: implements `generate-register` and `carried`.
4. `tools/build-scoot-term.sh`, run on samiam:
   - reads the private site file;
   - writes `site.enc` and the zip;
   - prints the checksum;
   - never echoes the password.
5. **Publish step to the edge.** Brandon's go-ahead is needed before the first publish, because anything on the edge is public-facing.
6. **Test** on a clean Windows account, in both modes:
   - after guest mode, `~/.ssh`, the Terminal fragments folder and `%TEMP%` show nothing left behind;
   - after `-Uninstall`, the same holds for trusted mode.

## 7. Rules

- **Public repo:** no addresses, user names, key material or passwords, ever. The site file and the password stay on samiam and in Brandon's head.
- **Never overwrite a published version.**
- **Questions go to Brandon in plain text,** each with a default.
