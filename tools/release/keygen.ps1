# OX release key generator. Run ONCE. Copyright (c) 2026 OX. Apache-2.0.
# Makes an RSA-3072 key pair:
#   private -> %USERPROFILE%\.ox-signing\ox_release_private.xml   (NEVER commit or share; back it up offline)
#   public  -> launcher\ox_release_public.xml                     (committed; baked into the launcher)
# Losing the private key means existing launchers can never auto-update again.
$ErrorActionPreference = "Stop"
$repo = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$dir = Join-Path $env:USERPROFILE ".ox-signing"
$priv = Join-Path $dir "ox_release_private.xml"
$pub = Join-Path $repo "launcher\ox_release_public.xml"
if (Test-Path $priv) { Write-Host "A private key already exists at $priv - refusing to overwrite it." -ForegroundColor Yellow; exit 1 }
New-Item -ItemType Directory -Force $dir | Out-Null
$rsa = New-Object System.Security.Cryptography.RSACryptoServiceProvider 3072
try {
    [IO.File]::WriteAllText($priv, $rsa.ToXmlString($true))
    [IO.File]::WriteAllText($pub, $rsa.ToXmlString($false))
} finally { $rsa.PersistKeyInCsp = $false; $rsa.Dispose() }
# only the current user can read the private key
icacls $dir /inheritance:r /grant:r "$($env:USERNAME):(OI)(CI)F" | Out-Null
Write-Host "Private key: $priv  (back this up somewhere safe and offline)" -ForegroundColor Green
Write-Host "Public key:  $pub   (commit this)"
