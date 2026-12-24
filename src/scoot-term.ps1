<#
.SYNOPSIS
scoot-term: Brandon's terminal environment on any Windows machine (spec docs/SPEC_scoot-term_v1.md).

.DESCRIPTION
Trusted: installs and keeps the scripts, SSH host entries (a managed block in ~/.ssh/config),
         a key for this machine and the Windows Terminal dropdown.
Guest:   one locked-down temporary folder, nothing persistent; everything is wiped on exit.
The private part of the kit (site.enc) is opened with the kit password, in memory.

.PARAMETER Mode
Trusted or Guest. Asked for if omitted.
.PARAMETER Uninstall
Undo a trusted install on this machine. No password needed.
.PARAMETER WhatIf
Show what would be done; write nothing.
.PARAMETER KeyProvider
Override the key provider for every purpose (generate-register, carried; certificate and
staking are planned). Default: Trusted = generate-register, Guest = carried.
.PARAMETER SiteFile
Path to site.enc. Default: next to the kit's scoot-term.cmd.

.EXAMPLE
scoot-term.cmd -Mode Guest
scoot-term.cmd -Mode Trusted -WhatIf
scoot-term.cmd -Uninstall
#>
[CmdletBinding()]
param(
    [ValidateSet('Trusted', 'Guest')][string]$Mode,
    [switch]$Uninstall,
    [switch]$WhatIf,
    [string]$KeyProvider,
    [string]$SiteFile
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
Import-Module (Join-Path $here 'modules\SiteCrypto.psm1') -Force
Import-Module (Join-Path $here 'modules\KeyProvider.psm1') -Force

$BlockBegin = '# >>> scoot-term >>>'
$BlockEnd   = '# <<< scoot-term <<<'
$InstallDir = Join-Path $env:LOCALAPPDATA 'scoot-term'
$StatePath  = Join-Path $InstallDir 'state.json'
$SourceRepo = 'C:\source\scoot-win-term'
$SshDir     = Join-Path $HOME '.ssh'
$SshConfig  = Join-Path $SshDir 'config'
$Utf8NoBom  = New-Object Text.UTF8Encoding $false

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Plan([string]$Text) { Write-Host "  [WhatIf] $Text" -ForegroundColor Yellow }
function SshPath([string]$p) { '"' + ($p -replace '\\', '/') + '"' }

function Get-KitSiteFile {
    if ($SiteFile) { return $SiteFile }
    foreach ($c in @((Join-Path $here '..\site.enc'), (Join-Path $here 'site.enc'))) {
        if (Test-Path -LiteralPath $c) { return (Resolve-Path -LiteralPath $c).ProviderPath }
    }
    throw "site.enc not found next to the kit. Use -SiteFile."
}

function Open-Site {
    $path = Get-KitSiteFile
    for ($try = 1; $try -le 3; $try++) {
        $pw = Read-Host -AsSecureString "Kit password"
        Say "Unlocking (a few seconds)..." DarkGray
        try { $s = Unprotect-ScootSite -Path $path -Password $pw; $pw.Dispose(); return $s }
        catch {
            $pw.Dispose()
            if ($_.Exception.Message -notlike 'Wrong password*') { throw }
            Say "Wrong password (or the file is damaged)." Red
        }
    }
    throw "Three wrong passwords. Nothing was written."
}

function Get-SshExe {
    $c = Get-Command ssh.exe, ssh -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $c) { throw "ssh not found. Install the Windows 'OpenSSH Client' optional feature (Settings > Apps > Optional features)." }
    $c.Source
}

function Get-KeysByPurpose($Site, [string]$KeyDir, [string]$ModeName, [string]$DefaultProvider) {
    # purpose -> key record, asking the provider for each purpose the hosts use.
    $prov = if ($KeyProvider) { $KeyProvider } else { $DefaultProvider }
    $map = @{}
    foreach ($purpose in ($Site.hosts | ForEach-Object { $_.purpose } | Sort-Object -Unique)) {
        $k = Get-ScootKey -Purpose $purpose -Provider $prov -Site $Site -KeyDir $KeyDir -Mode $ModeName -WhatIf:$WhatIf
        if ($k) { $map[$purpose] = $k } else { Say "No '$prov' key for '$purpose': its hosts are skipped." DarkYellow }
    }
    $map
}

function Get-KnownHostsLines($Site) {
    foreach ($h in $Site.hosts) { foreach ($hk in @($h.hostkeys)) { if ($hk) { "scoot-term-$($h.alias) $hk" } } }
}

function New-SshConfigText($Site, $Keys, [string]$KnownHostsFile, [switch]$Guest) {
    $sb = New-Object Text.StringBuilder
    foreach ($h in $Site.hosts) {
        $k = $Keys[$h.purpose]; if (-not $k) { continue }
        [void]$sb.AppendLine("Host $($h.alias)")
        [void]$sb.AppendLine("    HostName $($h.hostname)")
        [void]$sb.AppendLine("    Port $($h.port)")
        [void]$sb.AppendLine("    User $($h.user)")
        [void]$sb.AppendLine("    IdentityFile $(SshPath $k.Path)")
        [void]$sb.AppendLine("    IdentitiesOnly yes")
        [void]$sb.AppendLine("    ForwardAgent no")
        if ($h.proxyjump) { [void]$sb.AppendLine("    ProxyJump $($h.proxyjump)") }
        foreach ($o in @($h.ssh)) { if ($o) { [void]$sb.AppendLine("    $o") } }
        $pinned = @($h.hostkeys | Where-Object { $_ }).Count -gt 0
        if ($pinned) {
            # Host keys carried in site.enc: check against them, under an alias of their own.
            [void]$sb.AppendLine("    HostKeyAlias scoot-term-$($h.alias)")
            [void]$sb.AppendLine("    StrictHostKeyChecking yes")
        }
        if ($Guest) {
            [void]$sb.AppendLine("    UserKnownHostsFile $(SshPath $KnownHostsFile)")
            [void]$sb.AppendLine("    IdentityAgent none")
            [void]$sb.AppendLine("    ForwardX11 no")
            if (-not $pinned) { [void]$sb.AppendLine("    StrictHostKeyChecking accept-new") }
        } elseif ($pinned) {
            [void]$sb.AppendLine("    UserKnownHostsFile ~/.ssh/known_hosts $(SshPath $KnownHostsFile)")
        }
        [void]$sb.AppendLine()
    }
    $sb.ToString().TrimEnd() + "`n"
}

function Remove-ManagedBlock([string]$Text) {
    $pattern = '(?ms)^' + [regex]::Escape($BlockBegin) + '.*?^' + [regex]::Escape($BlockEnd) + '[^\n]*\n?'
    [regex]::Replace($Text, $pattern, '')
}

function Write-TextFile([string]$Path, [string]$Text) {
    $tmp = "$Path.scoot-term.tmp"
    [IO.File]::WriteAllText($tmp, $Text, $Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-HostsConf($Site, [string]$Path) {
    $lines = @('# Written by scoot-term from the kit. name|ssh alias|tab color|icon')
    foreach ($h in $Site.hosts) { $lines += "$($h.name)|$($h.alias)|$($h.color)|$($h.icon)" }
    [IO.File]::WriteAllLines($Path, [string[]]$lines, $Utf8NoBom)
}

# =========================================================================== Terminal settings
$ToolsFragment = 'scoot-term-desktop.json'

function ConvertFrom-Jsonc([string]$Text) {
    # Windows Terminal's settings.json allows comments and trailing commas; ConvertFrom-Json
    # in PowerShell 5.1 allows neither. Strip both, outside strings only.
    $sb = New-Object Text.StringBuilder; $i = 0; $n = $Text.Length; $inStr = $false
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($inStr) {
            [void]$sb.Append($c)
            if ($c -eq '\' -and $i + 1 -lt $n) { [void]$sb.Append($Text[$i + 1]); $i += 2; continue }
            if ($c -eq '"') { $inStr = $false }
            $i++
        } elseif ($c -eq '"') { $inStr = $true; [void]$sb.Append($c); $i++ }
        elseif ($c -eq '/' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '/') { while ($i -lt $n -and $Text[$i] -ne "`n") { $i++ } }
        elseif ($c -eq '/' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '*') { $j = $Text.IndexOf('*/', $i + 2); $i = if ($j -lt 0) { $n } else { $j + 2 } }
        elseif ($c -eq ',') {
            $j = $i + 1; while ($j -lt $n -and [char]::IsWhiteSpace($Text[$j])) { $j++ }
            if ($j -lt $n -and ($Text[$j] -eq '}' -or $Text[$j] -eq ']')) { $i++ } else { [void]$sb.Append($c); $i++ }
        } else { [void]$sb.Append($c); $i++ }
    }
    $sb.ToString() | ConvertFrom-Json
}

function Set-Prop($Obj, [string]$Name, $Value) { $Obj | Add-Member -NotePropertyName $Name -NotePropertyValue $Value -Force }

function Get-TerminalSettingsPath {
    foreach ($c in @(
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe\LocalState\settings.json'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\Windows Terminal\settings.json'))) {
        if (Test-Path -LiteralPath $c) { return $c }
    }
    # Terminal never opened here: write the packaged location if the package exists.
    $pkg = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.WindowsTerminal_8wekyb3d8bbwe\LocalState'
    if (Test-Path -LiteralPath (Split-Path $pkg)) { return (Join-Path $pkg 'settings.json') }
    return $null
}

function Merge-TerminalSettings($Wt) {
    # Desktop key bindings, actions, profile defaults and global settings into this machine's
    # settings.json (desktop wins on conflicts). Backs the file up first. Returns the backup path.
    $path = Get-TerminalSettingsPath
    if (-not $path) { Say "Windows Terminal not found: desktop key bindings and settings skipped." DarkYellow; return $null }
    $s = if (Test-Path -LiteralPath $path) { ConvertFrom-Jsonc ([IO.File]::ReadAllText($path)) } else { [pscustomobject]@{} }
    if (-not $s) { $s = [pscustomobject]@{} }

    foreach ($p in $Wt.globals.PSObject.Properties) { Set-Prop $s $p.Name $p.Value }

    if (-not $s.profiles) { Set-Prop $s 'profiles' ([pscustomobject]@{ defaults = [pscustomobject]@{}; list = @() }) }
    if ($s.profiles -is [array]) { Set-Prop $s 'profiles' ([pscustomobject]@{ defaults = [pscustomobject]@{}; list = $s.profiles }) }
    if (-not $s.profiles.defaults) { Set-Prop $s.profiles 'defaults' ([pscustomobject]@{}) }
    foreach ($p in $Wt.defaults.PSObject.Properties) { Set-Prop $s.profiles.defaults $p.Name $p.Value }

    # actions: same id = replaced; old-style actions with the same keys = replaced
    $acts = @($s.actions | Where-Object { $_ })
    foreach ($a in @($Wt.actions)) {
        if ($a.id) { $acts = @($acts | Where-Object { $_.id -ne $a.id }) }
        if ($a.keys) { $acts = @($acts | Where-Object { -not ($_.keys -and ("$($_.keys)" -eq "$($a.keys)")) }) }
        $acts += $a
    }
    Set-Prop $s 'actions' $acts
    # keybindings (newer format, {id, keys}): same keys = replaced
    $kb = @($s.keybindings | Where-Object { $_ })
    foreach ($b in @($Wt.keybindings)) { $kb = @($kb | Where-Object { "$($_.keys)" -ne "$($b.keys)" }); $kb += $b }
    if ($kb.Count) { Set-Prop $s 'keybindings' $kb }
    if (@($Wt.themes).Count) {
        $th = @($s.themes | Where-Object { $_ })
        foreach ($t in @($Wt.themes)) { $th = @($th | Where-Object { $_.name -ne $t.name }); $th += $t }
        Set-Prop $s 'themes' $th
    }

    $backup = $null
    if (Test-Path -LiteralPath $path) {
        $backup = "$path.before-scoot-term-$(Get-Date -Format yyyyMMdd-HHmmss)"
        Copy-Item -LiteralPath $path -Destination $backup
    } else { New-Item -ItemType Directory -Path (Split-Path $path) -Force | Out-Null }
    Write-TextFile $path ($s | ConvertTo-Json -Depth 30)
    Say "Terminal: merged desktop key bindings and settings into $path" Green
    if ($backup) { Say "          backup of the old file: $backup" DarkGray }
    $backup
}

function Write-ToolsFragment($Wt, [string]$AppDir) {
    # Desktop colour schemes + an "agents" profile (the agent picker), as a fragment of its own.
    $agentsProfile = [pscustomobject][ordered]@{
        guid        = "{$(New-DeterministicGuid -Name 'scoot-win-term/scoot-term/agents')}"
        name        = 'agents (scoot)'
        commandline = "powershell.exe -NoProfile -ExecutionPolicy Bypass -NoExit -File `"$AppDir\Start-AgentSession.ps1`""
        tabTitle    = 'agents'
        hidden      = $false
    }
    $schemes = if ($Wt) { @($Wt.schemes) } else { @() }
    Write-TerminalFragment -Profiles @($agentsProfile) -Schemes $schemes -FragmentFileName $ToolsFragment
}

# =========================================================================== trusted
function Invoke-Trusted {
    $site = Open-Site
    $sshExe = Get-SshExe
    Say "Kit v$($site.kit_version) (built $($site.built)): trusted install on $env:COMPUTERNAME" Cyan

    # 1. Scripts
    $useRepo = Test-Path -LiteralPath "$SourceRepo\src\New-SshHostProfiles.ps1"
    $appDir = if ($useRepo) { "$SourceRepo\src" } else { Join-Path $InstallDir 'app' }
    if ($useRepo) { Say "Scripts: using the existing $SourceRepo (not copied)." }
    elseif ($WhatIf) { Plan "copy the kit's scripts to $appDir" }
    else {
        New-Item -ItemType Directory -Path $appDir -Force | Out-Null
        Copy-Item -Path (Join-Path $here '*') -Destination $appDir -Recurse -Force
        Say "Scripts: installed to $appDir" Green
    }

    # 2. Keys
    $keyDir = Join-Path $SshDir 'scoot-term'
    $keys = Get-KeysByPurpose $site $keyDir 'Trusted' 'generate-register'

    # 3. SSH config managed block (+ pinned host keys)
    $khFile = Join-Path $InstallDir 'known_hosts'
    $khLines = @(Get-KnownHostsLines $site)
    $block = "$BlockBegin`n# Managed by scoot-term kit v$($site.kit_version). Re-running replaces this block; -Uninstall removes it.`n" +
             (New-SshConfigText $site $keys $khFile) + "$BlockEnd`n"
    $old = if (Test-Path -LiteralPath $SshConfig) { [IO.File]::ReadAllText($SshConfig) } else { '' }
    $rest = Remove-ManagedBlock $old
    foreach ($h in $site.hosts) {
        if ($rest -match "(?mi)^\s*Host\s+(.*\s)?$([regex]::Escape($h.alias))(\s|$)") {
            Say "Note: ~/.ssh/config already has 'Host $($h.alias)' outside the managed block. The block goes first, so its settings win." DarkYellow
        }
    }
    if ($WhatIf) {
        Plan "write this block at the top of ${SshConfig}:"; Write-Host $block
        if ($khLines.Count) { Plan "write $($khLines.Count) pinned host key(s) to $khFile" }
    } else {
        New-Item -ItemType Directory -Path $SshDir -Force | Out-Null
        New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
        if ($khLines.Count) { [IO.File]::WriteAllLines($khFile, [string[]]$khLines, $Utf8NoBom) }
        Write-TextFile $SshConfig ($block + "`n" + $rest.TrimStart("`n"))
        Say "SSH: wrote the managed block in $SshConfig" Green
    }

    # 4. Register a newly generated key on each host
    $need = @($keys.Values | Where-Object { $_.NeedsRegistration } | Sort-Object Path -Unique)
    foreach ($k in $need) {
        $hostsFor = @($site.hosts | Where-Object { $keys[$_.purpose] -and $keys[$_.purpose].Path -eq $k.Path })
        Say "`nThis machine's key ($($k.Comment)) must be in ~/.ssh/authorized_keys on: $(($hostsFor | ForEach-Object alias) -join ', ')" Cyan
        Write-Host $k.PublicKey
        if ($WhatIf) { continue }
        try { Set-Clipboard -Value $k.PublicKey; Say "(copied to the clipboard)" DarkGray } catch { }
        $ans = Read-Host "Add that line on each host (or ask the host's session to), then press Enter to test. S = skip"
        if ($ans -match '^[sS]') { continue }
        foreach ($h in $hostsFor) {
            & $sshExe -o BatchMode=yes -o ConnectTimeout=8 $h.alias exit 2>$null
            if ($LASTEXITCODE -eq 0) { Say "  $($h.alias): connects" Green } else { Say "  $($h.alias): does not connect yet (exit $LASTEXITCODE)" DarkYellow }
        }
    }

    # 5. Windows Terminal dropdown
    $hostsConf = Join-Path $InstallDir 'hosts.conf'
    if ($WhatIf) { Plan "write $hostsConf and run New-SshHostProfiles.ps1 (Windows Terminal dropdown)" }
    else {
        Write-HostsConf $site $hostsConf
        & (Join-Path $appDir 'New-SshHostProfiles.ps1') -HostsConfPath $hostsConf
    }

    # 6. Desktop Terminal settings (schemes, key bindings, defaults) and the agents profile
    $wtBackup = $null
    if ($WhatIf) {
        Plan "write fragment ${ToolsFragment}: agents profile + $(if ($site.wt) { @($site.wt.schemes).Count } else { 0 }) desktop colour scheme(s)"
        if ($site.wt) { Plan "merge $(@($site.wt.actions).Count) action(s), $(@($site.wt.keybindings).Count) key binding(s), profile defaults and global settings into this machine's Terminal settings.json (backup first)" }
        else { Plan "no desktop Terminal settings in this kit: settings.json untouched" }
    } else {
        Import-Module (Join-Path $appDir 'modules\FragmentWriter.psm1') -Force
        Import-Module (Join-Path $appDir 'modules\Guid.psm1') -Force
        $f = Write-ToolsFragment $site.wt $appDir
        Say "Terminal: agents profile$(if ($site.wt) { ' and desktop colour schemes' }) in $f" Green
        if ($site.wt) { $wtBackup = Merge-TerminalSettings $site.wt }
    }

    # 7. State, for -Uninstall
    if (-not $WhatIf) {
        $prior = if (Test-Path -LiteralPath $StatePath) { Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } else { $null }
        $keyList = @($keys.Values | Sort-Object Path -Unique | ForEach-Object { [ordered]@{ path = $_.Path; provider = $_.Provider; comment = $_.Comment } })
        if ($prior) { foreach ($pk in @($prior.keys)) { if ($keyList.path -notcontains $pk.path) { $keyList += $pk } } }
        $state = [ordered]@{
            kit_version = $site.kit_version
            installed   = (Get-Date).ToString('s')
            app_dir     = $appDir
            app_copied  = (-not $useRepo)
            keys        = $keyList
            fragment    = 'ssh-hosts.json'
            fragments   = @('ssh-hosts.json', $ToolsFragment)
            wt_backup   = $(if ($wtBackup) { $wtBackup } elseif ($prior -and $prior.wt_backup) { $prior.wt_backup } else { $null })
        }
        [IO.File]::WriteAllText($StatePath, ($state | ConvertTo-Json -Depth 5), $Utf8NoBom)
        Say "`nDone. Open Windows Terminal's dropdown (restart it if the hosts don't show). Undo with: scoot-term.cmd -Uninstall" Green
    } else {
        Say "`n(-WhatIf: nothing was written)" Yellow
    }
}

# =========================================================================== uninstall
function Invoke-Uninstall {
    $receipt = New-Object Collections.Generic.List[string]
    $state = if (Test-Path -LiteralPath $StatePath) { Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } else { $null }
    if (-not $state) { Say "No scoot-term install record ($StatePath). Removing only the managed SSH block, if any." DarkYellow }

    if (Test-Path -LiteralPath $SshConfig) {
        $old = [IO.File]::ReadAllText($SshConfig); $new = Remove-ManagedBlock $old
        if ($new -ne $old) {
            if ($WhatIf) { Plan "remove the managed block from $SshConfig" } else { Write-TextFile $SshConfig $new.TrimStart("`n") }
            $receipt.Add("managed block in $SshConfig")
        }
    }
    if ($state) {
        $fdir = Join-Path $env:LOCALAPPDATA "Microsoft\Windows Terminal\Fragments\scoot-win-term"
        $names = if ($state.fragments) { @($state.fragments) } else { @($state.fragment) }
        foreach ($fn in $names) {
            $frag = Join-Path $fdir $fn
            if (-not (Test-Path -LiteralPath $frag)) { continue }
            if ($WhatIf) { Plan "delete $frag" } else { Remove-Item -LiteralPath $frag -Force }
            $receipt.Add("Terminal fragment $frag")
        }
        if (-not $WhatIf -and (Test-Path -LiteralPath $fdir) -and -not (Get-ChildItem -LiteralPath $fdir -Force)) { Remove-Item -LiteralPath $fdir -Force; $receipt.Add("empty folder $fdir") }
        $revoke = @()
        foreach ($k in @($state.keys)) {
            if (-not (Test-Path -LiteralPath $k.path)) { continue }
            if ($WhatIf) { Plan "wipe and delete key $($k.path)" }
            elseif (-not (Remove-ScootKeyFile -Path $k.path)) { Say "Could not delete $($k.path); delete it by hand." Red }
            $receipt.Add("key $($k.path)")
            if ($k.provider -eq 'generate-register') { $revoke += $k.comment }
        }
        $kd = Join-Path $SshDir 'scoot-term'
        if (-not $WhatIf -and (Test-Path -LiteralPath $kd) -and -not (Get-ChildItem -LiteralPath $kd -Force)) { Remove-Item -LiteralPath $kd -Force }
    }
    if (Test-Path -LiteralPath $InstallDir) {
        if ($WhatIf) { Plan "delete $InstallDir (scripts, hosts.conf, known_hosts, state)" }
        else {
            try { Remove-Item -LiteralPath $InstallDir -Recurse -Force } catch { Say "Could not fully delete ${InstallDir}: $($_.Exception.Message)" Red }
        }
        $receipt.Add("folder $InstallDir")
    }

    Say "`nRemoved:" Cyan
    if ($receipt.Count) { $receipt | ForEach-Object { Say "  $_" } } else { Say "  nothing (no install found)" }
    if ($revoke) {
        Say "`nRevoke on each host: delete the authorized_keys line ending in" Cyan
        $revoke | Sort-Object -Unique | ForEach-Object { Say "  $_" }
    }
    if ($state -and $state.wt_backup) {
        Say "`nTerminal settings.json keeps the merged desktop settings. To go back, restore:" Cyan
        Say "  $($state.wt_backup)"
    }
    if ($WhatIf) { Say "(-WhatIf: nothing was removed)" Yellow }
}

# =========================================================================== guest
function Invoke-Guest {
    $site = Open-Site
    $sshExe = Get-SshExe
    Say "Kit v$($site.kit_version) (built $($site.built)): GUEST session on $env:COMPUTERNAME" Cyan

    $session = Join-Path ([IO.Path]::GetTempPath()) ("scoot-term-" + [Guid]::NewGuid().ToString('N').Substring(0, 12))
    $cfg = Join-Path $session 'ssh_config'
    $kh  = Join-Path $session 'known_hosts'
    $keys = @{}
    try {
        if ($WhatIf) { Plan "create $session (current user only)" }
        else { New-Item -ItemType Directory -Path $session | Out-Null; Set-OwnerOnlyAcl -Path $session }

        $keys = Get-KeysByPurpose $site $session 'Guest' 'carried'
        $text = New-SshConfigText $site $keys $kh -Guest
        $khLines = @(Get-KnownHostsLines $site)
        $hosts = @($site.hosts | Where-Object { $keys[$_.purpose] })
        if ($WhatIf) {
            Plan "write ${cfg}:"; Write-Host $text
            Plan "write $kh ($($khLines.Count) pinned host key(s))"
            Plan "then offer: $(($hosts | ForEach-Object alias) -join ', '); wipe everything on exit"
            return
        }
        [IO.File]::WriteAllText($cfg, $text, $Utf8NoBom)
        [IO.File]::WriteAllLines($kh, [string[]]$khLines, $Utf8NoBom)
        $site = $null   # drop the decrypted payload; the keys are on disk in the session only
        if (-not $hosts.Count) { Say "No host has a carried key. Nothing to connect to." Red; return }

        $wt = Get-Command wt.exe -ErrorAction SilentlyContinue
        while ($true) {
            Say "`nHosts:" Cyan
            for ($i = 0; $i -lt $hosts.Count; $i++) { Say ("  {0}  {1}" -f ($i + 1), $hosts[$i].name) }
            $hint = if ($wt) { "number = connect here, t<number> = new Terminal tab, q = quit and wipe" } else { "number = connect, q = quit and wipe" }
            $ans = (Read-Host $hint).Trim()
            if ($ans -match '^[qQ]') { break }
            if ($ans -match '^([tT]?)(\d+)$' -and [int]$Matches[2] -ge 1 -and [int]$Matches[2] -le $hosts.Count) {
                $h = $hosts[[int]$Matches[2] - 1]
                if ($Matches[1] -and $wt) {
                    & $wt.Source -w 0 new-tab --title $h.name $sshExe -F $cfg $h.alias
                    Say "Opened a tab. Its session ends when you close it; quitting here wipes the key (open sessions stay up)." DarkGray
                } else {
                    & $sshExe -F $cfg $h.alias
                }
            }
        }
    } finally {
        # Runs on q, on errors and on Ctrl+C.
        if (-not $WhatIf) {
            $receipt = New-Object Collections.Generic.List[string]; $failed = $false
            foreach ($k in ($keys.Values | Sort-Object Path -Unique)) {
                if (Remove-ScootKeyFile -Path $k.Path) { $receipt.Add("key $($k.Comment) (wiped)") } else { $failed = $true }
            }
            if (Test-Path -LiteralPath $session) {
                try { Remove-Item -LiteralPath $session -Recurse -Force -ErrorAction Stop; $receipt.Add("session folder $session") }
                catch { $failed = $true; Say "Could not delete ${session}: $($_.Exception.Message)" Red }
            }
            Say "`nRemoved:" Cyan; $receipt | ForEach-Object { Say "  $_" }
            if ($failed) {
                Say "CLEANUP INCOMPLETE. Delete $session by hand, and from a trusted machine revoke the travel key:" Red
                $keys.Values | Where-Object { $_.Provider -eq 'carried' } | ForEach-Object Comment | Sort-Object -Unique | ForEach-Object { Say "  $_" Red }
            } else {
                Say "Guest session clean. (A compromised machine could still have seen the password: see README.)" Green
            }
        }
    }
}

# =========================================================================== main
if ($Uninstall) { Invoke-Uninstall; return }
if (-not $Mode) {
    $a = Read-Host "scoot-term: T = trusted (install and keep), G = guest (one-time, wiped on exit)"
    $Mode = switch -Regex ($a) { '^[tT]' { 'Trusted' } '^[gG]' { 'Guest' } default { throw "No mode chosen." } }
}
if ($Mode -eq 'Trusted') { Invoke-Trusted } else { Invoke-Guest }
