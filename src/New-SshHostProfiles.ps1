<#
.SYNOPSIS
Adds a Windows Terminal dropdown profile for each host in hosts.conf: a plain
"ssh.exe <alias>" tab, no PuTTY session needed. Writes its own fragment file
(ssh-hosts.json) next to the PuTTY one, so the two never overwrite each other.
Never touches settings.json.

.PARAMETER WhatIf
Print the fragment JSON instead of writing it.

.EXAMPLE
.\New-SshHostProfiles.ps1 -WhatIf
.\New-SshHostProfiles.ps1
#>
[CmdletBinding()]
param(
    [switch]$WhatIf,
    [string]$HostsConfPath
)

$here = $PSScriptRoot
Import-Module (Join-Path $here 'modules\FragmentWriter.psm1') -Force
Import-Module (Join-Path $here 'modules\Guid.psm1') -Force

if (-not $HostsConfPath) { $HostsConfPath = Join-Path $here 'hosts.conf' }
if (-not (Test-Path $HostsConfPath)) { throw "Not found: $HostsConfPath" }

$defaultIcon = 'ms-appx:///ProfileIcons/{9acb9455-ca41-5af7-950f-6bca1bc9722f}.png'
$profiles = @()

# Only hosts this PC can actually reach get a profile: the alias must be a Host in
# ~/.ssh/config. So one hosts.conf serves every PC (the laptop has no samiam-cable).
$sshConfig = Join-Path $HOME '.ssh\config'
$aliases = @{}
if (Test-Path $sshConfig) {
    foreach ($l in Get-Content $sshConfig) {
        if ($l -match '^\s*Host\s+(.+)$') {
            foreach ($a in ($Matches[1] -split '\s+')) { if ($a -and $a -notmatch '[*?!]') { $aliases[$a.ToLower()] = $true } }
        }
    }
} else {
    Write-Warning "No $sshConfig. Every host will be skipped."
}

foreach ($line in Get-Content $HostsConfPath) {
    $t = $line.Trim()
    if (-not $t -or $t.StartsWith('#')) { continue }
    $f = $t -split '\|'
    $name  = $f[0].Trim()
    $alias = if ($f.Count -gt 1 -and $f[1].Trim()) { $f[1].Trim() } else { $name }
    if (-not $aliases.ContainsKey($alias.ToLower())) {
        Write-Host "Skipping '$name': no 'Host $alias' in $sshConfig" -ForegroundColor DarkYellow
        continue
    }
    $color = if ($f.Count -gt 2) { $f[2].Trim() } else { '' }
    $icon  = $defaultIcon
    if ($f.Count -gt 3 -and $f[3].Trim()) {
        $p = Join-Path $here $f[3].Trim()
        if (Test-Path $p) { $icon = $p } else { Write-Warning "Icon not found for '$name': $p (using default)" }
    }

    $p = [ordered]@{
        guid        = "{$(New-DeterministicGuid -Name "scoot-win-term/ssh-host/$name")}"
        name        = $name
        commandline = "ssh.exe $alias"
        tabTitle    = $name
        icon        = $icon
        hidden      = $false
    }
    if ($color) { $p.tabColor = $color }
    $profiles += [PSCustomObject]$p
}

if ($profiles.Count -eq 0) {
    Write-Warning "No hosts in $HostsConfPath. Nothing to write."
    return
}

$result = Write-TerminalFragment -Profiles $profiles -FragmentFileName 'ssh-hosts.json' -WhatIf:$WhatIf

if ($WhatIf) {
    Write-Output $result
    Write-Host "`n(-WhatIf: nothing written)" -ForegroundColor Yellow
} else {
    Write-Host "Wrote $($profiles.Count) profile(s) to:`n$result" -ForegroundColor Green
    Write-Host "Open Windows Terminal's profile dropdown; restart Terminal if they don't show." -ForegroundColor Yellow
}
