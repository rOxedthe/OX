# The commit and push are already done (34cd223). This only creates the GitHub release.
Set-Location "$env:USERPROFILE\OX"
$d = "$env:USERPROFILE\OX\dist\release\0.3.9"
$notes = "Skins on every gun, smoother styling. Player skin looks now cover the whole gun and every gun you pick up, first-person hands line up with the gun, and skin styling no longer causes lag or hitches. After updating, click Install OX once and restart Splitgate."
gh release create v0.3.9 "$d\OXLauncher-0.3.9.zip" "$d\manifest.json" "$d\manifest.json.sig" --title "OX Launcher 0.3.9" --notes $notes
Write-Host ""
Write-Host "Done. Press Enter to close."
Read-Host
