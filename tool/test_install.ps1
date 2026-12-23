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

# A newer version waiting: the same program plus a changed and an added file.
New-Item -ItemType Directory -Force "$dir\update\new" | Out-Null
Copy-Item "$Release\*" "$dir\update\new" -Recurse -Force
'nou' | Out-File "$dir\update\new\data\flutter_assets\nc_new.txt"
'vechi' | Out-File "$dir\data\flutter_assets\NOTICES.Z"
'{"build": 999999, "version": "9.9"}' | Out-File -Encoding ascii "$dir\update\ready.json"
$t = Get-Date
Start-Process "$dir\Ncommander.exe"
Check (WaitFor 40 { (Test-Path "$dir\data\flutter_assets\nc_new.txt") -and -not (Test-Path "$dir\update\ready.json") }) 'the update was put in place'
Check ((Get-Item "$dir\data\flutter_assets\NOTICES.Z").Length -eq (Get-Item "$Release\data\flutter_assets\NOTICES.Z").Length) 'changed files were replaced'
Check (WaitFor 25 { Running $dir | Where-Object { $_.Path -eq "$dir\Ncommander.exe" -and $_.MainWindowHandle -ne 0 } }) 'the program opened again, from its own folder'
Write-Host "      ready again after $([int]((Get-Date) - $t).TotalMilliseconds) ms"
Check ((Get-Content "$dir\Ncommander.json" -Raw).Length -gt 50) 'settings are still there'
Check (WaitFor 25 { -not (Test-Path "$dir\update\new") -and -not (Test-Path "$dir\update\old") }) 'nothing is left behind'

# A second window keeps the files in use: the update waits, nothing breaks.
New-Item -ItemType Directory -Force "$dir\update\new" | Out-Null
Copy-Item "$Release\*" "$dir\update\new" -Recurse -Force
'{"build": 999999, "version": "9.9"}' | Out-File -Encoding ascii "$dir\update\ready.json"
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
