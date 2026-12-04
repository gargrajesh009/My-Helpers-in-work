# Adds Work Log Bot to Windows start-up and starts it now.
# Run again with -Uninstall to remove it from start-up.
param([switch]$Uninstall)

$lnkPath = Join-Path ([Environment]::GetFolderPath('Startup')) 'Work Log Bot.lnk'

if ($Uninstall) {
    if (Test-Path $lnkPath) { Remove-Item $lnkPath }
    Write-Host 'Removed from start-up. (Use Exit in the tray menu to stop the running bot.)'
    return
}

$bot = Join-Path $PSScriptRoot 'WorkLogBot.ps1'
$ps  = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arg = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$bot`""

$shell = New-Object -ComObject WScript.Shell
$lnk = $shell.CreateShortcut($lnkPath)
$lnk.TargetPath = $ps
$lnk.Arguments = $arg
$lnk.WorkingDirectory = $PSScriptRoot
$lnk.WindowStyle = 7
$lnk.Description = 'Work Log Bot'
$lnk.Save()

Start-Process -FilePath $ps -ArgumentList $arg -WindowStyle Hidden
Write-Host "Installed: it will start with Windows. Look for the blue clock icon in the tray (you may need to click ^ to see it)."
