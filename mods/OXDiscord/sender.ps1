# OX Discord sender: posts every JSON file in the outbox to the Discord webhook, oldest
# first, deleting each after a successful post. Started hidden by the OXDiscord mod;
# exits ~30s after Splitgate closes. Writes a heartbeat file so only one copy runs.
param(
    [Parameter(Mandatory = $true)][string]$Url,
    [Parameter(Mandatory = $true)][string]$Outbox,
    [Parameter(Mandatory = $true)][string]$Heartbeat
)
$ErrorActionPreference = "Continue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$failed = Join-Path $Outbox "failed"
$gone = 0
$tries = @{}
while ($true) {
    [IO.File]::WriteAllText($Heartbeat, [string][int][double]::Parse((Get-Date -UFormat %s)))
    if (Get-Process PortalWars2-Win64-Shipping -ErrorAction SilentlyContinue) { $gone = 0 } else { $gone++ }
    if ($gone -ge 10) { break }
    Get-ChildItem -Path $Outbox -Filter *.json -File -ErrorAction SilentlyContinue | Sort-Object Name | ForEach-Object {
        $file = $_
        try {
            $body = [IO.File]::ReadAllBytes($file.FullName)
            Invoke-RestMethod -Uri $Url -Method Post -ContentType "application/json; charset=utf-8" -Body $body -TimeoutSec 15 | Out-Null
            Remove-Item $file.FullName -Force
            Start-Sleep -Milliseconds 1200          # stay well under Discord's webhook rate limit
        } catch {
            $code = 0
            try { $code = [int]$_.Exception.Response.StatusCode } catch {}
            if ($code -eq 429) { Start-Sleep -Seconds 5; return }
            $tries[$file.Name] = 1 + [int]$tries[$file.Name]
            if ($tries[$file.Name] -ge 3 -or ($code -ge 400 -and $code -lt 500)) {
                New-Item -ItemType Directory -Force -Path $failed | Out-Null
                Move-Item $file.FullName (Join-Path $failed $file.Name) -Force
                Add-Content (Join-Path $failed "errors.txt") ("{0}  {1}  HTTP {2}  {3}" -f (Get-Date), $file.Name, $code, $_.Exception.Message)
            }
        }
    }
    Start-Sleep -Seconds 3
}
Remove-Item $Heartbeat -Force -ErrorAction SilentlyContinue
