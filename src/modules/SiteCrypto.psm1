# scoot-term: opens site.enc, the private part of the kit (spec §3).
#
# Format "SCT1" (written by tools/scoot_term_build.py):
#   magic 'SCT1' (4) | iterations uint32 big-endian (4) | salt (16) | iv (16) | ciphertext | tag (32)
#   master  = PBKDF2-HMAC-SHA256(password UTF-8, salt, iterations, 32 bytes)
#   encKey  = HMAC-SHA256(master, "scoot-term enc")
#   macKey  = HMAC-SHA256(master, "scoot-term mac")
#   tag     = HMAC-SHA256(macKey, everything before the tag)      (encrypt-then-MAC)
#   ciphertext = AES-256-CBC(encKey, iv, PKCS7(payload JSON, UTF-8))
#
# Only .NET classes that Windows PowerShell 5.1 (.NET Framework 4.7.2+) has, so no extra
# tools are needed. The tag is checked before anything is decrypted: a wrong password
# fails cleanly and nothing is written anywhere.

$script:Magic = [byte[]](0x53, 0x43, 0x54, 0x31)   # 'SCT1'
$script:MinIterations = 600000

function ConvertFrom-SecureStringToUtf8 {
    # Returns the password as UTF-8 bytes without making a managed string. The caller
    # zeroes the array when done.
    param([Parameter(Mandatory)][System.Security.SecureString]$Secure)
    $ptr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($Secure)
    $chars = New-Object char[] $Secure.Length
    try {
        [Runtime.InteropServices.Marshal]::Copy($ptr, $chars, 0, $Secure.Length)
        return ,([Text.Encoding]::UTF8.GetBytes($chars))
    } finally {
        [Array]::Clear($chars, 0, $chars.Length)
        [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr)
    }
}

function Get-HmacSha256 {
    param([byte[]]$Key, [byte[]]$Data)
    $h = New-Object System.Security.Cryptography.HMACSHA256 (, $Key)
    try { return ,($h.ComputeHash($Data)) } finally { $h.Dispose() }
}

function Test-BytesEqual {
    # Constant-time comparison.
    param([byte[]]$A, [byte[]]$B)
    if ($A.Length -ne $B.Length) { return $false }
    $diff = 0
    for ($i = 0; $i -lt $A.Length; $i++) { $diff = $diff -bor ($A[$i] -bxor $B[$i]) }
    return ($diff -eq 0)
}

function Unprotect-ScootSite {
    <#
    .SYNOPSIS
    Decrypts site.enc and returns the payload object. Throws "Wrong password or damaged
    file" when the tag does not match; never returns partial data.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][System.Security.SecureString]$Password
    )
    $blob = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Path).ProviderPath)
    if ($blob.Length -lt (4 + 4 + 16 + 16 + 16 + 32)) { throw "site.enc is too short to be valid." }
    for ($i = 0; $i -lt 4; $i++) {
        if ($blob[$i] -ne $script:Magic[$i]) { throw "site.enc is not a scoot-term SCT1 file." }
    }
    $iter = ([int]$blob[4] -shl 24) -bor ([int]$blob[5] -shl 16) -bor ([int]$blob[6] -shl 8) -bor [int]$blob[7]
    if ($iter -lt $script:MinIterations) { throw "site.enc uses too few PBKDF2 iterations ($iter)." }

    $salt = New-Object byte[] 16; [Array]::Copy($blob, 8, $salt, 0, 16)
    $iv   = New-Object byte[] 16; [Array]::Copy($blob, 24, $iv, 0, 16)
    $bodyLen = $blob.Length - 32
    $ctLen = $bodyLen - 40
    if ($ctLen -le 0 -or ($ctLen % 16) -ne 0) { throw "site.enc is damaged (bad length)." }
    $ct  = New-Object byte[] $ctLen; [Array]::Copy($blob, 40, $ct, 0, $ctLen)
    $tag = New-Object byte[] 32;     [Array]::Copy($blob, $bodyLen, $tag, 0, 32)
    $body = New-Object byte[] $bodyLen; [Array]::Copy($blob, 0, $body, 0, $bodyLen)

    $pw = ConvertFrom-SecureStringToUtf8 -Secure $Password
    $master = $null; $encKey = $null; $macKey = $null; $plain = $null
    try {
        try {
            $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes ($pw, $salt, $iter, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        } catch {
            throw "This machine's .NET has no PBKDF2-SHA256 (needs .NET Framework 4.7.2+ or PowerShell 7)."
        }
        try { $master = $kdf.GetBytes(32) } finally { $kdf.Dispose() }

        $encKey = Get-HmacSha256 -Key $master -Data ([Text.Encoding]::ASCII.GetBytes('scoot-term enc'))
        $macKey = Get-HmacSha256 -Key $master -Data ([Text.Encoding]::ASCII.GetBytes('scoot-term mac'))
        $expect = Get-HmacSha256 -Key $macKey -Data $body
        if (-not (Test-BytesEqual $expect $tag)) { throw "Wrong password or damaged file." }

        $aes = [System.Security.Cryptography.Aes]::Create()
        try {
            $aes.KeySize = 256
            $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
            $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
            $aes.Key = $encKey
            $aes.IV = $iv
            $dec = $aes.CreateDecryptor()
            try { $plain = $dec.TransformFinalBlock($ct, 0, $ct.Length) } finally { $dec.Dispose() }
        } finally { $aes.Dispose() }

        $json = [Text.Encoding]::UTF8.GetString($plain)
        $obj = $json | ConvertFrom-Json
        if ($obj.format -ne 1) { throw "site.enc payload format $($obj.format) is not supported by this script." }
        return $obj
    } finally {
        foreach ($b in @($pw, $master, $encKey, $macKey, $plain)) { if ($b) { [Array]::Clear($b, 0, $b.Length) } }
    }
}

Export-ModuleMember -Function Unprotect-ScootSite
