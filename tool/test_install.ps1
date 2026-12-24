# Real run on Windows: the installer, settings beside the program, an update
# put in place at start, and uninstalling.
param([string]$Setup, [string]$Release)
$ErrorActionPreference = 'Stop'
function Check($ok, $what) { if ($ok) { Write-Host "OK    $what" } else { Write-Host "::error::$what"; exit 1 } }
function Running($dir) { Get-Process Ncommander -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($dir, 'OrdinalIgnoreCase') } }
function StopIn($dir) { Running $dir | Stop-Process -Force; Start-Sleep -Seconds 2 }
function WaitFor($sec, [scriptblock]$f) { for ($i = 0; $i -lt $sec; $i++) { if (& $f) { return $true }; Start-Sleep -Seconds 1 }; return $false }

$dir = Join-Path (Resolve-Path $env:TEMP).Path 'Ncommander test'
$dir = (New-Item -ItemType Directory -Force $dir).FullName
$dir = (Get-Item $dir).FullName
$p = Start-Process $Setup -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART', "/DIR=`"$dir`"" -PassThru -Wait
Check ($p.ExitCode -eq 0) "installer finished (code $($p.ExitCode))"
Check (Test-Path "$dir\Ncommander.exe") 'program installed'
Check (Test-Path "$dir\msvcp140.dll") 'Visual C++ files are beside it'

Start-Process "$dir\Ncommander.exe"
Check (WaitFor 25 { Test-Path "$dir\Ncommander.json" }) 'settings are saved beside the program'
Check ([bool](Get-Process Ncommander -ErrorAction SilentlyContinue)) 'it keeps running'
Get-Process Ncommander | ForEach-Object { Write-Host "      $($_.Path)" }
$dir = Split-Path (Get-Process Ncommander | Select-Object -First 1).Path
StopIn $dir

# A "newer version" waiting beside the program: the same files, one of them
# changed and one added.
$so = (Get-FileHash "$Release\data\app.so").Hash
$exe = (Get-FileHash "$Release\Ncommander.exe").Hash
function Stage {
  Remove-Item "$dir\update" -Recurse -Force -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Force "$dir\update\new" | Out-Null
  Copy-Item "$Release\*" "$dir\update\new" -Recurse -Force
  'nou' | Out-File "$dir\update\new\data\flutter_assets\nc_new.txt"
  Remove-Item "$dir\data\flutter_assets\nc_new.txt" -ErrorAction SilentlyContinue
  '{"build": 999999, "version": "9.9"}' | Out-File -Encoding ascii "$dir\update\ready.json"
}
function Windowed { @(Running $dir | Where-Object { $_.Path -eq "$dir\Ncommander.exe" -and $_.MainWindowHandle -ne 0 }) }
function Whole($what) {
  Check ((Get-FileHash "$dir\Ncommander.exe").Hash -eq $exe -and (Get-FileHash "$dir\data\app.so").Hash -eq $so) "$what`: program files are whole"
  Check ((Get-Content "$dir\Ncommander.json" -Raw).Length -gt 50) "$what`: settings are still there"
}
function Log { if (Test-Path "$dir\update.log") { Get-Content "$dir\update.log" | ForEach-Object { Write-Host "      $_" }; Remove-Item "$dir\update.log" } }

Write-Host '--- update at start'
Stage
$t = Get-Date
Start-Process "$dir\Ncommander.exe"
Check (WaitFor 40 { (Test-Path "$dir\update\ok") -and (Windowed) }) 'the new version opened and confirmed'
Write-Host "      after $([int]((Get-Date) - $t).TotalMilliseconds) ms"
Check (Test-Path "$dir\data\flutter_assets\nc_new.txt") 'the new files are in place'
Start-Sleep -Seconds 2
Check (@(Running $dir).Count -eq 1) 'the old one is gone'
Whole 'update'
Check (WaitFor 25 { -not (Test-Path "$dir\update") }) 'nothing is left behind'
Log; StopIn $dir

Write-Host '--- three impatient double clicks'
Stage
1..3 | ForEach-Object { Start-Process "$dir\Ncommander.exe"; Start-Sleep -Milliseconds 250 }
Check (WaitFor 40 { @(Windowed).Count -ge 1 -and -not (Test-Path "$dir\update\ready.json") }) 'it opens, updated'
Start-Sleep -Seconds 8
Whole 'impatient'
Check (Test-Path "$dir\data\flutter_assets\nc_new.txt") 'the new files are in place'
Log; StopIn $dir
Start-Process "$dir\Ncommander.exe"
Check (WaitFor 20 { Windowed }) 'and it opens again afterwards'
StopIn $dir

foreach ($case in 'blocked', 'dies at once', 'file in use') {
  Write-Host "--- new version: $case"
  Stage
  $hold = $null
  if ($case -eq 'blocked') { 'nu e un program' | Out-File "$dir\update\new\Ncommander.exe" }
  if ($case -eq 'dies at once') { Copy-Item "$env:SystemRoot\System32\whoami.exe" "$dir\update\new\Ncommander.exe" -Force }
  if ($case -eq 'file in use') { $hold = [IO.File]::Open("$dir\data\flutter_assets\NOTICES.Z", 'Open', 'Read', 'None') }
  Start-Process "$dir\Ncommander.exe"
  Check (WaitFor 60 { Windowed }) "$case`: the old version opens"
  if ($hold) { $hold.Close() }
  Whole $case
  Check (-not (Test-Path "$dir\update\ready.json")) "$case`: not tried again at every start"
  Log; StopIn $dir
  Start-Process "$dir\Ncommander.exe"
  Check (WaitFor 20 { Windowed }) "$case`: opens normally the next time"
  StopIn $dir
}

# A second window keeps the files in use: the update waits, nothing breaks.
Write-Host '--- two windows'
Remove-Item "$dir\update" -Recurse -Force -ErrorAction SilentlyContinue
Start-Process "$dir\Ncommander.exe"
Check (WaitFor 20 { Windowed }) 'first window'
Start-Sleep -Seconds 7
Stage
Start-Process "$dir\Ncommander.exe"
Start-Sleep -Seconds 8
Check (@(Running $dir).Count -eq 2) 'a second window opens normally'
Check (Test-Path "$dir\update\ready.json") 'the update waits while another window is open'
StopIn $dir

$p = Start-Process "$dir\unins000.exe" -ArgumentList '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART' -PassThru -Wait
Check (WaitFor 20 { -not (Test-Path "$dir\Ncommander.exe") }) 'uninstalled'
Check (Test-Path "$dir\Ncommander.json") 'settings stay unless you ask to delete them'
Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
exit 0
