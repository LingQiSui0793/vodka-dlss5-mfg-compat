param([switch]$Uninstall)
# VODKA DLSS5 + MFG compat v20 installer - author: Hua / LingQisui
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

function Pick-VodkaFolder {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = 'Select your VODKA folder (contains vodka-launcher.exe)'
    if ($dlg.ShowDialog() -ne 'OK') { return $null }
    return $dlg.SelectedPath
}

$folder = Pick-VodkaFolder
if (-not $folder) { Write-Host 'Cancelled.'; pause; exit }
$hasLauncher = (Test-Path (Join-Path $folder 'vodka-launcher.exe')) -or (Test-Path (Join-Path $folder 'vodka-continued-launcher.exe')) -or (Test-Path (Join-Path $folder 'vodka.exe'))
if (-not $hasLauncher) {
    [System.Windows.Forms.MessageBox]::Show('This folder does not look like a VODKA folder (no launcher found).', 'DLSS5+MFG compat') | Out-Null
    exit 1
}

$configDir = Join-Path $env:APPDATA 'app.skuza.vodka'
$config = Join-Path $configDir 'launcher-config.json'
$backup = Join-Path $configDir 'launcher-config.backup-before-compat.json'
$srcDir = Split-Path -Parent $MyInvocation.MyCommand.Path

if ($Uninstall) {
    if (Test-Path $backup) {
        Copy-Item $backup $config -Force
        Write-Host 'Restored backup launcher-config.json.'
    } else {
        Write-Host 'No backup found; edit larpExe in launcher-config.json manually.'
    }
    Write-Host 'Uninstall done. You can delete vodka-compat-v20.exe and the launch bat from the VODKA folder.'
    pause; exit
}

# copy payload
Copy-Item (Join-Path $srcDir 'vodka-compat-v20.exe') (Join-Path $folder 'vodka-compat-v20.exe') -Force
Copy-Item (Join-Path $srcDir 'launch-vodka-dlss5-mfg-compat.bat') (Join-Path $folder 'launch-vodka-dlss5-mfg-compat.bat') -Force

# backup + edit config
if (-not (Test-Path $configDir)) { New-Item -ItemType Directory $configDir | Out-Null }
if ((Test-Path $config) -and -not (Test-Path $backup)) { Copy-Item $config $backup }
$json = if (Test-Path $config) { Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json } else { [pscustomobject]@{} }
$exePath = Join-Path $folder 'vodka-compat-v20.exe'
if ($json.PSObject.Properties['larpExe']) { $json.larpExe = $exePath }
else { $json | Add-Member -NotePropertyName larpExe -NotePropertyValue $exePath }
$json | ConvertTo-Json -Depth 10 | Set-Content $config -Encoding UTF8

# desktop shortcut to the bat
$desktop = [Environment]::GetFolderPath('Desktop')
$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut((Join-Path $desktop 'VODKA DLSS5+MFG compat.lnk'))
$lnk.TargetPath = Join-Path $folder 'launch-vodka-dlss5-mfg-compat.bat'
$lnk.WorkingDirectory = $folder
$lnk.Save()

Write-Host 'Installed. Launch VODKA from the desktop shortcut "VODKA DLSS5+MFG compat".'
Write-Host 'In game: DLSS frame generation 4x, MFG Unlocker on, Neural Rendering on, Reflex on.'
pause
