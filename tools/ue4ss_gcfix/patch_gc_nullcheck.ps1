# UE4SS v4.0.0 (Splitgate 2 build) - adds the missing null check to the AActor __gc metamethod.
# PowerShell port of patch_gc_nullcheck.py (same bytes, same checks) so hosts need no Python.
#
# Crash it fixes: EXCEPTION_ACCESS_VIOLATION reading 0x0 at UE4SS.dll+0x2BE223
#   (LuaMadeSimple::Lua::new_metatable<LuaType::AActor> __gc: lua_touserdata() can return NULL,
#    the destructor is then called on it). Valid objects behave exactly as before.
#
# Usage:  powershell -ExecutionPolicy Bypass -File patch_gc_nullcheck.ps1 -Dll "<...>\ue4ss\UE4SS.dll" [-Check]
# Undo:   copy UE4SS.dll.pre-gcfix back over UE4SS.dll
param([Parameter(Mandatory = $true)][string]$Dll, [switch]$Check)

$SITE = 0x2BE21E
$SITE_BYTES = [byte[]](0x33,0xD2,0x48,0x8B,0xC8,0x4C,0x8B,0x00,0x41,0xFF,0x10,0x33,0xC0,0x48,0x83,0xC4,0x28,0xC3)
$CAVE_OFF_IN_TEXT = 0xD1FCF0
$CAVE = [byte[]](0x48,0x85,0xC0, 0x74,0x0B, 0x33,0xD2, 0x48,0x8B,0xC8, 0x4C,0x8B,0x00, 0x41,0xFF,0x10, 0x33,0xC0, 0x48,0x83,0xC4,0x28, 0xC3)

if (-not (Test-Path $Dll)) { Write-Output "REFUSED: $Dll not found"; exit 2 }
$d = [IO.File]::ReadAllBytes($Dll)
$pe = [BitConverter]::ToInt32($d, 0x3C)
$nsec = [BitConverter]::ToUInt16($d, $pe + 6)
$opt = [BitConverter]::ToUInt16($d, $pe + 20)
$base = $pe + 24 + $opt
$text = $null
for ($i = 0; $i -lt $nsec; $i++) {
    $o = $base + $i * 40
    $name = [Text.Encoding]::ASCII.GetString($d, $o, 8).TrimEnd([char]0)
    if ($name -eq ".text") {
        $text = @{ hdr = $o; vsize = [BitConverter]::ToUInt32($d, $o + 8); va = [BitConverter]::ToUInt32($d, $o + 12)
                   rawsize = [BitConverter]::ToUInt32($d, $o + 16); rawptr = [BitConverter]::ToUInt32($d, $o + 20) }
    }
}
if (-not $text) { Write-Output "REFUSED: no .text section"; exit 2 }
$fSite = $text.rawptr + ($SITE - $text.va)
$fCave = $text.rawptr + $CAVE_OFF_IN_TEXT
$caveRva = $text.va + $CAVE_OFF_IN_TEXT
$rel = [BitConverter]::GetBytes([int32]($caveRva - ($SITE + 5)))
$jmp = [byte[]](@(0xE9) + $rel)

function Same([byte[]]$a, [int]$off, [byte[]]$b) {
    for ($k = 0; $k -lt $b.Length; $k++) { if ($a[$off + $k] -ne $b[$k]) { return $false } }
    return $true
}
if ((Same $d $fSite $jmp) -and (Same $d $fCave $CAVE)) { Write-Output "already patched"; exit 0 }
if (-not (Same $d $fSite $SITE_BYTES)) { Write-Output "REFUSED: bytes at the crash site are not the expected UE4SS v4.0.0 code"; exit 2 }
if ($CAVE_OFF_IN_TEXT + $CAVE.Length -gt $text.rawsize) { Write-Output "REFUSED: cave outside .text"; exit 2 }
for ($k = 0; $k -lt $CAVE.Length + 8; $k++) { if ($d[$fCave + $k] -ne 0) { Write-Output "REFUSED: the cave area is not free"; exit 2 } }
if ($Check) { Write-Output "not patched yet; patch would apply cleanly"; exit 0 }

$bak = "$Dll.pre-gcfix"
if (-not (Test-Path $bak)) { Copy-Item $Dll $bak }
[Array]::Copy($CAVE, 0, $d, $fCave, $CAVE.Length)
[Array]::Copy($jmp, 0, $d, $fSite, 5)
$newv = [Math]::Max([uint32]$text.vsize, [uint32]($CAVE_OFF_IN_TEXT + $CAVE.Length))
[Array]::Copy([BitConverter]::GetBytes([uint32]$newv), 0, $d, $text.hdr + 8, 4)
[IO.File]::WriteAllBytes($Dll, $d)
Write-Output ("patched: jmp at rva 0x{0:X} -> cave rva 0x{1:X} (backup {2})" -f $SITE, $caveRva, (Split-Path $bak -Leaf))
exit 0
