# Sign a file with the OX release key -> <file>.sig (base64 RSA-SHA256, PKCS#1 v1.5).
# Copyright (c) 2026 OX. Apache-2.0.
param([Parameter(Mandatory)][string]$File)
$ErrorActionPreference = "Stop"
$priv = Join-Path $env:USERPROFILE ".ox-signing\ox_release_private.xml"
if (-not (Test-Path $priv)) { throw "No release key at $priv. Run tools\release\keygen.ps1 first." }
$rsa = New-Object System.Security.Cryptography.RSACng
$rsa.FromXmlString([IO.File]::ReadAllText($priv))
$sig = $rsa.SignData([IO.File]::ReadAllBytes($File), [Security.Cryptography.HashAlgorithmName]::SHA256, [Security.Cryptography.RSASignaturePadding]::Pkcs1)
[IO.File]::WriteAllText("$File.sig", [Convert]::ToBase64String($sig))
Write-Host "signed $File"
