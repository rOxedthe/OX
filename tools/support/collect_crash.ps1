# OX crash collector. Run it right AFTER a crash, BEFORE opening Splitgate again
# (the game wipes UE4SS.log on every launch). Makes OX_crash_<time>.zip on the Desktop.
$ErrorActionPreference = 'SilentlyContinue'
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$work = Join-Path $env:TEMP "ox_crash_$stamp"
New-Item -ItemType Directory -Force $work | Out-Null

# find the game through Steam's library list
$steam = (Get-ItemProperty 'HKCU:\Software\Valve\Steam').SteamPath
$libs = @($steam)
$vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
if (Test-Path $vdf) { $libs += (Select-String -Path $vdf -Pattern '"path"\s+"([^"]+)"' | ForEach-Object { $_.Matches[0].Groups[1].Value -replace '\\\\', '\' }) }
$ue = $null
foreach ($l in $libs) { $p = Join-Path $l 'steamapps\common\Splitgate 2\PortalWars2\Binaries\Win64\ue4ss'; if (Test-Path $p) { $ue = $p; break } }

$got = @()
if ($ue) {
    foreach ($f in 'UE4SS.log', 'UE4SS-settings.ini') { if (Test-Path "$ue\$f") { Copy-Item "$ue\$f" $work; $got += $f } }
    if (Test-Path "$ue\Mods\mods.txt") { Copy-Item "$ue\Mods\mods.txt" $work; $got += 'mods.txt' }
    if (Test-Path "$ue\Mods\shared\OXCommon\ox_version.txt") { Copy-Item "$ue\Mods\shared\OXCommon\ox_version.txt" $work; $got += 'ox_version.txt' }
}
# the game's own crash report: newest one from the last 6 hours
$rep = Join-Path $env:LOCALAPPDATA 'PortalWars2\.sentry-native\reports'
$dmp = Get-ChildItem $rep -File | Where-Object { $_.LastWriteTime -gt (Get-Date).AddHours(-6) } | Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($dmp) { Copy-Item $dmp.FullName $work; $got += $dmp.Name }
# the game's own log
$glog = Join-Path $env:LOCALAPPDATA 'PortalWars2\Saved\Logs\PortalWars2.log'
if (Test-Path $glog) { Copy-Item $glog $work; $got += 'PortalWars2.log' }

$zip = Join-Path ([Environment]::GetFolderPath('Desktop')) "OX_crash_$stamp.zip"
Compress-Archive -Path "$work\*" -DestinationPath $zip -Force
Remove-Item $work -Recurse -Force
Write-Host ""
Write-Host "Collected: $($got -join ', ')"
if (-not $dmp) { Write-Host "(no game crash report from the last 6 hours - fine if it froze instead of crashing)" }
Write-Host ""
Write-Host "Send this file to Oxed:  $zip"
Write-Host ""
Read-Host "Press Enter to close"
