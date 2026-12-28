param([switch]$Uninstall)
# VODKA DLSS5 + MFG compat v32 installer - author: Hua / LingQisui
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms

$dlg = New-Object System.Windows.Forms.FolderBrowserDialog
$dlg.Description = 'Select your VODKA folder (contains vodka-launcher.exe)'
if ($dlg.ShowDialog() -ne 'OK') { Write-Host 'Cancelled.'; pause; exit }
$folder = $dlg.SelectedPath

$found = @('vodka-launcher.exe','vodka-continued-launcher.exe','vodka.exe') |
    Where-Object { Test-Path (Join-Path $folder $_) }
if (-not $found) {
    [System.Windows.Forms.MessageBox]::Show('No VODKA launcher found in this folder.', 'DLSS5+MFG compat v32') | Out-Null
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
    Write-Host 'Uninstall done. You can delete vodka-compat-v32.exe and the launch bat from the VODKA folder.'
    pause; exit
}

Copy-Item (Join-Path $srcDir 'vodka-compat-v32.exe') (Join-Path $folder 'vodka-compat-v32.exe') -Force
Copy-Item (Join-Path $srcDir 'launch-vodka-dlss5-mfg-compat.bat') (Join-Path $folder 'launch-vodka-dlss5-mfg-compat.bat') -Force

if (-not (Test-Path $configDir)) { New-Item -ItemType Directory $configDir | Out-Null }
if ((Test-Path $config) -and -not (Test-Path $backup)) { Copy-Item $config $backup }
$json = if (Test-Path $config) { Get-Content $config -Raw -Encoding UTF8 | ConvertFrom-Json } else { [pscustomobject]@{} }
$exePath = Join-Path $folder 'vodka-compat-v32.exe'
# launcher-config may nest exe path under paths.larpExe or top-level larpExe
if ($json.PSObject.Properties['paths'] -and $json.paths.PSObject.Properties['larpExe']) {
    $json.paths.larpExe = $exePath
} elseif ($json.PSObject.Properties['larpExe']) {
    $json.larpExe = $exePath
} elseif ($json.PSObject.Properties['paths']) {
    $json.paths | Add-Member -NotePropertyName larpExe -NotePropertyValue $exePath
} else {
    $json | Add-Member -NotePropertyName larpExe -NotePropertyValue $exePath
}
$json | ConvertTo-Json -Depth 10 | Set-Content $config -Encoding UTF8

$desktop = [Environment]::GetFolderPath('Desktop')
$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut((Join-Path $desktop 'VODKA DLSS5+MFG compat.lnk'))
$lnk.TargetPath = Join-Path $folder 'launch-vodka-dlss5-mfg-compat.bat'
$lnk.WorkingDirectory = $folder
$lnk.Save()

Write-Host 'Installed v32. Launch VODKA from the desktop shortcut "VODKA DLSS5+MFG compat".'
Write-Host 'In game: DLSS frame generation 4x, MFG Unlocker on, Neural Rendering on, Reflex on.'
pause
