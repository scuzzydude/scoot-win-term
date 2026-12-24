scoot-term: Brandon's terminal environment on any Windows machine
==================================================================

Before you type the password anywhere, check the download:
  PowerShell:  Get-FileHash .\scoot-term_vN.zip -Algorithm SHA256
  The hash must match the one you were sent separately (chat or SMS).

Then:
  1. Right-click the zip > Extract All.
  2. Open the extracted folder and double-click scoot-term.cmd
     (or run it from a terminal, with options:)

     scoot-term.cmd -Mode Guest            one-time session, wiped on exit
     scoot-term.cmd -Mode Trusted          install and keep (your own machines)
     scoot-term.cmd -Mode Trusted -WhatIf  show what would be done, write nothing
     scoot-term.cmd -Uninstall             undo a trusted install

Needs: Windows 10 or 11 with the OpenSSH Client (Settings > Apps > Optional features)
and Windows PowerShell 5.1 (built in). No 7-Zip, nothing else to install.

What is in the zip
  scoot-term.cmd, src\   public scripts; nothing secret.
  site.enc               the private part: host list and the travel key. AES-256,
                         unlocked by your password inside the script, in memory.
                         A wrong password writes nothing.

Trusted mode
  - Scripts go to %LOCALAPPDATA%\scoot-term (or it uses C:\source\scoot-win-term if present).
  - SSH host entries go in ~/.ssh/config between "# >>> scoot-term >>>" and
    "# <<< scoot-term <<<". Re-running replaces only that block.
  - A new key is made for this machine (comment scoot-term:<machine>:<date>). Its public
    half is shown so it can be added to each host; the script then tests the connection.
  - The Windows Terminal dropdown gets one profile per host (with the desktop's tab
    colours), an "agents (scoot)" profile for the agent picker, and the desktop's colour
    schemes. "samiam panels" opens samiam with Cockpit, Portainer and mission control on
    localhost:9090, :9443 and :8082.
  - If the kit carries the desktop's Terminal settings, its key bindings, actions, profile
    defaults (font etc.) and global settings are merged into this machine's settings.json.
    The desktop wins on conflicts; the old file is kept as settings.json.before-scoot-term-<time>.
  - -Uninstall removes the block, the dropdown file, the keys it made and the install
    folder, and lists the key comments to delete from the hosts' authorized_keys.

Guest mode
  - Everything lives in one new folder under %TEMP%, readable only by you.
  - ssh runs with the session's own config and known_hosts; ~/.ssh is never read or
    written. No Terminal profiles, no environment variables, no registry, no saved
    credentials, no agent forwarding.
  - Uses the travel key carried in site.enc.
  - On quit (q), on error or on Ctrl+C: the key file is overwritten and deleted, the
    folder is deleted, and a receipt says what was removed. If cleanup fails it says
    so: delete the folder by hand and revoke the travel key from a trusted machine.

What guest mode cannot protect against
  A compromised machine. A keylogger can capture the kit password, and anything running
  as you can copy the travel key while the session is open. That is why the carried key
  is a dedicated travel key that can be revoked on its own (delete its line,
  scoot-term:travel:<date>, from the hosts' authorized_keys), and why short-lived
  certificates are the planned replacement. After using a machine you don't trust,
  revoke the travel key and have a new kit built.
