# OX Launcher 0.3.10 - publish the GitHub release (commit + push are already done). Double-click publish_0.3.10.bat.
$log = "$env:USERPROFILE\OX\tools\release\publish_0.3.10.log"
Start-Transcript -Path $log -Force | Out-Null
Set-Location "$env:USERPROFILE\OX"
$ver = '0.3.10'
$d = "$env:USERPROFILE\OX\dist\release\$ver"
Write-Host "Pushing any last commits..." -ForegroundColor Cyan
git push 2>&1 | Out-Host
$notes = "$env:USERPROFILE\OX\tools\release\notes_$ver.md"
$pn = Get-Content "$env:USERPROFILE\OX\launcher\ui\patchnotes.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$entry = $pn | Where-Object { $_.version -eq $ver } | Select-Object -First 1
$body = "**$($entry.title)**`n`n" + (($entry.items | ForEach-Object { "- $_" }) -join "`n")
[IO.File]::WriteAllText($notes, $body, (New-Object Text.UTF8Encoding $false))
Write-Host "Publishing v$ver (uploading 50 MB, give it a minute)..." -ForegroundColor Cyan
& gh release create "v$ver" "$d\OXLauncher-$ver.zip" "$d\manifest.json" "$d\manifest.json.sig" --title "OX Launcher $ver" --notes-file $notes 2>&1 | Out-Host
if ($LASTEXITCODE -ne 0) {
    Write-Host "create failed (exit $LASTEXITCODE) - trying to upload into an existing release..." -ForegroundColor Yellow
    & gh release upload "v$ver" "$d\OXLauncher-$ver.zip" "$d\manifest.json" "$d\manifest.json.sig" --clobber 2>&1 | Out-Host
    & gh release edit "v$ver" --draft=false 2>&1 | Out-Host
}
& gh release view "v$ver" 2>&1 | Select-Object -First 6 | Out-Host
Stop-Transcript | Out-Null
Write-Host ""
Read-Host "Finished - press Enter to close"
