# OX Launcher 0.3.13 - commit, push and publish the GitHub release. Double-click publish_0.3.13.bat.
$ver = '0.3.13'
$repo = "$env:USERPROFILE\OX"
$d = "$repo\dist\release\$ver"
Start-Transcript -Path "$repo\dist\publish_$ver.log" -Force | Out-Null
Set-Location $repo
function Stop-Here($msg) { Write-Host ""; Write-Host "STOPPED: $msg" -ForegroundColor Red; Stop-Transcript | Out-Null; Read-Host "Nothing more was done - press Enter to close"; exit 1 }
foreach ($f in "OXLauncher-$ver.zip", "manifest.json", "manifest.json.sig") { if (-not (Test-Path "$d\$f")) { Stop-Here "$f is missing - the build isn't finished yet" } }
$m = Get-Content "$d\manifest.json" -Raw -Encoding UTF8 | ConvertFrom-Json
if ($m.version -ne $ver -or $m.sha256 -ne (Get-FileHash "$d\OXLauncher-$ver.zip" -Algorithm SHA256).Hash.ToLower()) { Stop-Here "the zip doesn't match its manifest" }
& gh auth status | Out-Host
if ($LASTEXITCODE -ne 0) { Stop-Here "GitHub isn't signed in" }
& git add -- .gitignore NOTICE README.md SAFETY.md launcher mods tools
if ($LASTEXITCODE -ne 0) { Stop-Here "git add failed" }
Write-Host ""; Write-Host "These files go public on GitHub:" -ForegroundColor Cyan
& git --no-pager diff --cached --stat | Out-Host
Write-Host ""
if ((Read-Host "Type YES to publish OX Launcher $ver to everyone") -ne 'YES') { Stop-Here "you didn't type YES" }
& git diff --cached --quiet
if ($LASTEXITCODE -ne 0) { & git commit -m "OX Launcher ${ver}: $($m.notes[0].title)" | Out-Host; if ($LASTEXITCODE -ne 0) { Stop-Here "commit failed" } }
Write-Host "Pushing..." -ForegroundColor Cyan
& git push | Out-Host
if ($LASTEXITCODE -ne 0) { Stop-Here "push failed" }
$notes = "$repo\dist\notes_$ver.md"
$body = "**$($m.notes[0].title)**`n`n" + (($m.notes[0].items | ForEach-Object { "- $_" }) -join "`n")
[IO.File]::WriteAllText($notes, $body, (New-Object Text.UTF8Encoding $false))
Write-Host "Uploading about 50 MB, give it a minute..." -ForegroundColor Cyan
& gh release create "v$ver" "$d\OXLauncher-$ver.zip" "$d\manifest.json" "$d\manifest.json.sig" --title "OX Launcher $ver" --notes-file $notes | Out-Host
if ($LASTEXITCODE -ne 0) {
    Write-Host "create failed - trying to upload into an existing release..." -ForegroundColor Yellow
    & gh release upload "v$ver" "$d\OXLauncher-$ver.zip" "$d\manifest.json" "$d\manifest.json.sig" --clobber | Out-Host
    & gh release edit "v$ver" --draft=false | Out-Host
}
& gh release view "v$ver" | Select-Object -First 8 | Out-Host
$ok = $LASTEXITCODE -eq 0
Stop-Transcript | Out-Null
Write-Host ""
if ($ok) { Write-Host "LIVE." -ForegroundColor Green } else { Write-Host "Something failed - send Claude a screenshot." -ForegroundColor Red }
Read-Host "Press Enter to close"
