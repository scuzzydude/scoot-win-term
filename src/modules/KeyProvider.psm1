# scoot-term key providers (spec §4). The kit asks for a key by PURPOSE (samiam, dreamlab,
# ...). A provider decides where the key comes from and where its file lives; no other code
# names a key file.
#
#   generate-register  trusted        new ed25519 key on this machine; Brandon registers the public half
#   carried            guest, trusted the travel key carried encrypted in site.enc
#   certificate        later          short-lived SSH certificate signed by the host
#   staking            eventually     approval through BigMo (Scoot login rework)
#
# A provider is a scriptblock taking one hashtable (Purpose, Site, KeyDir, Mode, WhatIf)
# and returning a key record:
#   [pscustomobject]@{ Purpose; Provider; Path; PublicKey; Comment; Created; NeedsRegistration }
# New providers plug in with Register-ScootKeyProvider; nothing else changes.

$script:Providers = @{}
$script:Issued = @{}   # cache per provider+key, so one key serves several purposes

function Test-IsWindowsHost {
    return ($PSVersionTable.PSEdition -eq 'Desktop') -or ($IsWindows -eq $true)
}

function Set-OwnerOnlyAcl {
    <# Access for the current user only (Windows OpenSSH also refuses keys others can read). #>
    param([Parameter(Mandatory)][string]$Path)
    if (Test-IsWindowsHost) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $out = & icacls.exe $Path /inheritance:r /grant:r "*${sid}:(F)" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "icacls failed on ${Path}: $out" }
    } else {
        & chmod 700 $Path 2>$null; if ((Get-Item $Path).PSIsContainer -eq $false) { & chmod 600 $Path }
    }
}

function Remove-ScootKeyFile {
    <#
    .SYNOPSIS
    Overwrites a key file with random bytes, then deletes it (and its .pub). Returns $true
    when the private file is gone. (On SSDs an overwrite is best effort; the real
    protection is that the key is revocable.)
    #>
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $true }
    try {
        $len = (Get-Item -LiteralPath $Path).Length
        $junk = New-Object byte[] ([Math]::Max($len, 1))
        $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $rng.GetBytes($junk) } finally { $rng.Dispose() }
        $fs = [IO.File]::Open($Path, 'Open', 'Write', 'None')
        try { $fs.Write($junk, 0, $junk.Length); $fs.Flush($true) } finally { $fs.Dispose() }
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
    } catch {
        Write-Warning "Could not wipe ${Path}: $($_.Exception.Message)"
    }
    if (Test-Path -LiteralPath "$Path.pub") { Remove-Item -LiteralPath "$Path.pub" -Force -ErrorAction SilentlyContinue }
    return -not (Test-Path -LiteralPath $Path)
}

function Register-ScootKeyProvider {
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Provide,
        [string[]]$Modes = @('Trusted', 'Guest')
    )
    $script:Providers[$Name] = @{ Provide = $Provide; Modes = $Modes }
}

function Get-ScootKeyProviderNames { $script:Providers.Keys | Sort-Object }

function Get-ScootKey {
    <#
    .SYNOPSIS
    Returns a key record for a purpose from the named provider, or $null when the provider
    has no key for that purpose (the caller skips those hosts).
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Purpose,
        [Parameter(Mandatory)][string]$Provider,
        [Parameter(Mandatory)]$Site,
        [Parameter(Mandatory)][string]$KeyDir,
        [Parameter(Mandatory)][ValidateSet('Trusted', 'Guest')][string]$Mode,
        [switch]$WhatIf
    )
    $p = $script:Providers[$Provider]
    if (-not $p) { throw "Unknown key provider '$Provider'. Known: $((Get-ScootKeyProviderNames) -join ', ')" }
    if ($p.Modes -notcontains $Mode) { throw "Key provider '$Provider' is not allowed in $Mode mode." }
    & $p.Provide @{ Purpose = $Purpose; Site = $Site; KeyDir = $KeyDir; Mode = $Mode; WhatIf = [bool]$WhatIf }
}

function Get-ScootKeyComment {
    # Every key the kit makes says which machine and date it belongs to (spec §4).
    "scoot-term:$($env:COMPUTERNAME):$(Get-Date -Format yyyyMMdd)"
}

function Reset-ScootKeyCache { $script:Issued = @{} }

# ---------------------------------------------------------------- generate-register
Register-ScootKeyProvider -Name 'generate-register' -Modes @('Trusted') -Provide {
    param($a)
    # One key per machine serves every purpose; each host registers the same public half.
    $path = Join-Path $a.KeyDir 'scoot-term_ed25519'
    $cacheKey = "generate-register|$path"
    if ($script:Issued.ContainsKey($cacheKey)) {
        $r = $script:Issued[$cacheKey]
        return [pscustomobject]@{ Purpose = $a.Purpose; Provider = $r.Provider; Path = $r.Path; PublicKey = $r.PublicKey; Comment = $r.Comment; Created = $false; NeedsRegistration = $r.NeedsRegistration }
    }
    $created = $false
    if (Test-Path -LiteralPath $path) {
        $pub = (Get-Content -LiteralPath "$path.pub" -Raw).Trim()
        $comment = ($pub -split '\s+', 3)[2]
    } elseif ($a.WhatIf) {
        $comment = Get-ScootKeyComment
        $pub = "(would generate ed25519 key '$comment')"
    } else {
        if (-not (Get-Command ssh-keygen.exe, ssh-keygen -ErrorAction SilentlyContinue)) {
            throw "ssh-keygen not found. Install the Windows 'OpenSSH Client' optional feature."
        }
        New-Item -ItemType Directory -Path $a.KeyDir -Force | Out-Null
        Set-OwnerOnlyAcl -Path $a.KeyDir
        $comment = Get-ScootKeyComment
        # Windows PowerShell 5.1 drops an empty-string native argument; '""' survives as "".
        $empty = if ($PSVersionTable.PSVersion.Major -lt 7) { '""' } else { '' }
        & ssh-keygen -q -t ed25519 -N $empty -C $comment -f $path | Out-Null
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $path)) { throw "ssh-keygen failed." }
        Set-OwnerOnlyAcl -Path $path
        $pub = (Get-Content -LiteralPath "$path.pub" -Raw).Trim()
        $created = $true
    }
    $r = [pscustomobject]@{ Purpose = $a.Purpose; Provider = 'generate-register'; Path = $path; PublicKey = $pub; Comment = $comment; Created = $created; NeedsRegistration = $true }
    $script:Issued[$cacheKey] = $r
    return $r
}

# ---------------------------------------------------------------- carried
Register-ScootKeyProvider -Name 'carried' -Modes @('Trusted', 'Guest') -Provide {
    param($a)
    $map = $a.Site.purposes.($a.Purpose)
    if (-not $map -or -not $map.carried) { return $null }
    $id = $map.carried
    $k = @($a.Site.keys | Where-Object { $_.id -eq $id })[0]
    if (-not $k) { throw "site.enc names travel key '$id' for '$($a.Purpose)' but does not carry it." }
    $comment = ($k.public -split '\s+', 3)[2]
    $path = Join-Path $a.KeyDir ("travel_" + ($id -replace '[^A-Za-z0-9_-]', '_'))
    $cacheKey = "carried|$path"
    if ($script:Issued.ContainsKey($cacheKey)) {
        $r = $script:Issued[$cacheKey]
        return [pscustomobject]@{ Purpose = $a.Purpose; Provider = 'carried'; Path = $r.Path; PublicKey = $r.PublicKey; Comment = $r.Comment; Created = $false; NeedsRegistration = $false }
    }
    if (-not $a.WhatIf) {
        New-Item -ItemType Directory -Path $a.KeyDir -Force | Out-Null
        Set-OwnerOnlyAcl -Path $a.KeyDir
        # Create empty, lock down, then fill: the key is never readable by others.
        [IO.File]::WriteAllText($path, '')
        Set-OwnerOnlyAcl -Path $path
        $text = ($k.private -replace "`r`n", "`n")
        if (-not $text.EndsWith("`n")) { $text += "`n" }
        [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding $false))
    }
    $r = [pscustomobject]@{ Purpose = $a.Purpose; Provider = 'carried'; Path = $path; PublicKey = $k.public; Comment = $comment; Created = (-not $a.WhatIf); NeedsRegistration = $false }
    $script:Issued[$cacheKey] = $r
    return $r
}

# ---------------------------------------------------------------- later / eventually
Register-ScootKeyProvider -Name 'certificate' -Provide {
    param($a) throw "Key provider 'certificate' (short-lived SSH certificates) is planned, not built yet."
}
Register-ScootKeyProvider -Name 'staking' -Provide {
    param($a) throw "Key provider 'staking' (approval through BigMo) is planned, not built yet."
}

Export-ModuleMember -Function Get-ScootKey, Register-ScootKeyProvider, Get-ScootKeyProviderNames, Remove-ScootKeyFile, Set-OwnerOnlyAcl, Get-ScootKeyComment, Reset-ScootKeyCache, Test-IsWindowsHost
