# Makes Work Log Bot start when you sign in to Windows, and starts it now.
# Run again with -Uninstall to stop it starting with Windows.
#
# Uses a scheduled task "at sign-in", which starts right away. (The Startup folder,
# used as a fallback, can be held back by Windows for several minutes after sign-in.)
param([switch]$Uninstall)

$taskName = 'Work Log Bot'
$lnkPath  = Join-Path ([Environment]::GetFolderPath('Startup')) 'Work Log Bot.lnk'
$bot      = Join-Path $PSScriptRoot 'WorkLogBot.ps1'
$ps       = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$arg      = "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$bot`" -Quiet"

# remove any previous start-up entries
Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue
if (Test-Path $lnkPath) { Remove-Item $lnkPath }

if ($Uninstall) {
    Write-Host 'Work Log Bot will no longer start with Windows. (Use Exit in the tray menu to stop the running bot.)'
    return
}

$how = $null
try {
    $user     = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $action   = New-ScheduledTaskAction -Execute $ps -Argument $arg -WorkingDirectory $PSScriptRoot
    $trigger  = New-ScheduledTaskTrigger -AtLogOn -User $user
    $trigger.Delay = 'PT20S'                         # give the taskbar a moment to load
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
                    -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew -StartWhenAvailable
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Settings $settings `
        -Principal $principal -Description 'Starts Work Log Bot when you sign in.' -ErrorAction Stop | Out-Null
    $how = 'a scheduled task (starts about 20 seconds after you sign in)'
} catch {
    # Some company PCs don't allow scheduled tasks: fall back to the Startup folder.
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($lnkPath)
    $lnk.TargetPath = $ps
    $lnk.Arguments = $arg
    $lnk.WorkingDirectory = $PSScriptRoot
    $lnk.WindowStyle = 7
    $lnk.Description = 'Work Log Bot'
    $lnk.Save()
    $how = "the Startup folder (scheduled tasks are blocked here: $($_.Exception.Message)). Windows may take a few minutes after sign-in to start it"
}

Start-Process -FilePath $ps -ArgumentList $arg -WindowStyle Hidden
Write-Host "Installed using $how."
Write-Host 'Look for the blue clock icon in the tray (you may need to click ^ to see it).'
