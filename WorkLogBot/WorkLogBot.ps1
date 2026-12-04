<#
    Work Log Bot - a small tray app that helps you fill your timesheet.

    * Asks what you are working on (morning, every few hours, after you come back from being away).
    * Quietly records which app/window is in front once a minute (skips idle time).
    * Shows an end-of-day summary: time per task, progress notes, top windows.

    Everything stays on this PC in the data folder as CSV files.

    Usage:
      powershell -ExecutionPolicy Bypass -File WorkLogBot.ps1                     # run the tray bot
      powershell -ExecutionPolicy Bypass -File WorkLogBot.ps1 -PrintSummary today # print a summary (today|yesterday|yyyy-MM-dd)
#>
param(
    [string]$PrintSummary,
    [string]$DataFolder
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:Inv        = [Globalization.CultureInfo]::InvariantCulture
$script:ConfigPath = Join-Path $PSScriptRoot 'config.json'
$script:Pending    = New-Object System.Collections.ArrayList
$script:BreakPattern = '^(break|lunch|personal|away)\b'

# ====================================================================== config & storage

function Import-BotConfig {
    $cfg = [ordered]@{
        CheckInEveryMinutes      = 120
        IdleAfterMinutes         = 5
        AskAboutAwayAfterMinutes = 20
        DayEndTime               = '18:00'
        SampleEverySeconds       = 60
        DataFolder               = 'data'
    }
    if (Test-Path $script:ConfigPath) {
        try {
            $json = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
            foreach ($p in $json.PSObject.Properties) { if ($cfg.Contains($p.Name)) { $cfg[$p.Name] = $p.Value } }
        } catch { }
    } else {
        $cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8
    }
    $dir = if ($DataFolder) { $DataFolder } else { [string]$cfg.DataFolder }
    if (-not [IO.Path]::IsPathRooted($dir)) { $dir = Join-Path $PSScriptRoot $dir }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    $dayEnd = [TimeSpan]::FromHours(18)
    try { $dayEnd = [TimeSpan]::Parse([string]$cfg.DayEndTime, $script:Inv) } catch { }

    $script:Cfg     = $cfg
    $script:DataDir = $dir
    $script:DayEnd  = $dayEnd
}

function Write-BotLog([string]$Message) {
    try {
        $line = '{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss', $script:Inv), $Message
        Add-Content -Path (Join-Path $script:DataDir 'bot.log') -Value $line -Encoding UTF8
    } catch { }
}

function Get-DayFile([string]$Kind, [datetime]$Day) {
    Join-Path $script:DataDir ('{0}-{1}.csv' -f $Kind, $Day.ToString('yyyy-MM-dd', $script:Inv))
}

function Save-PendingRows {
    while ($script:Pending.Count -gt 0) {
        $item = $script:Pending[0]
        try {
            $item[1] | Export-Csv -Path $item[0] -Append -NoTypeInformation -Encoding UTF8 -ErrorAction Stop
        } catch {
            # Usually the CSV is open in Excel. Keep the rows and retry on the next tick.
            Write-BotLog "write delayed: $($_.Exception.Message)"
            return
        }
        $script:Pending.RemoveAt(0)
    }
}

function Add-Row([string]$Kind, $Row, [datetime]$Day = (Get-Date)) {
    [void]$script:Pending.Add(@((Get-DayFile $Kind $Day), $Row))
    Save-PendingRows
}

function Read-DayRows([string]$Kind, [datetime]$Day) {
    $file = Get-DayFile $Kind $Day
    if (Test-Path $file) { return @(Import-Csv -Path $file) }
    return @()
}

function Get-RecentTasks {
    $seen = @{}
    $list = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt 14; $i++) {
        $rows = @(Read-DayRows 'checkins' ((Get-Date).Date.AddDays(-$i)))
        for ($j = $rows.Count - 1; $j -ge 0; $j--) {
            $t = $rows[$j].Task
            if ($t -and -not $seen.ContainsKey($t) -and $t -notmatch $script:BreakPattern) {
                $seen[$t] = 1
                $list.Add($t)
            }
        }
    }
    return $list | Select-Object -First 20
}

# ====================================================================== summary

function Format-Dur([double]$Seconds) {
    $m = [int][math]::Round($Seconds / 60)
    '{0}h {1:00}m' -f [math]::Floor($m / 60), ($m % 60)
}

function Format-Hours([double]$Seconds) {
    # rounded to the nearest quarter hour, handy for timesheets
    '{0:0.00} h' -f ([math]::Round($Seconds / 900) / 4)
}

function Group-Seconds($Rows, [scriptblock]$Key) {
    $h = @{}
    foreach ($r in $Rows) {
        $k = [string](& $Key $r)
        if (-not $k) { $k = '(no task given)' }
        if (-not $h.ContainsKey($k)) {
            $h[$k] = [pscustomobject]@{ Name = $k; Sec = 0; Rows = (New-Object System.Collections.ArrayList) }
        }
        $h[$k].Sec += [int]$r.Seconds
        [void]$h[$k].Rows.Add($r)
    }
    $h.Values | Sort-Object Sec -Descending
}

function Get-DaySummary([datetime]$Day) {
    $act = @(Read-DayRows 'activity' $Day)
    $chk = @(Read-DayRows 'checkins' $Day)
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('Work summary - ' + $Day.ToString('dddd, dd MMM yyyy'))
    $out.Add('')
    if ($act.Count -eq 0 -and $chk.Count -eq 0) {
        $out.Add('Nothing recorded for this day.')
        return ($out -join "`r`n")
    }

    $total = 0; $work = 0
    foreach ($r in $act) {
        $s = [int]$r.Seconds
        $total += $s
        if ($r.Task -notmatch $script:BreakPattern) { $work += $s }
    }
    $times = @($act | ForEach-Object { $_.Time } | Sort-Object)
    if ($times.Count) { $out.Add(('Day span   : {0} - {1}' -f $times[0].Substring(0, 5), $times[-1].Substring(0, 5))) }
    $out.Add(('Work time  : {0}  ({1})' -f (Format-Dur $work), (Format-Hours $work)))
    if ($total -ne $work) { $out.Add(('Breaks     : {0}' -f (Format-Dur ($total - $work)))) }

    $pad = ' ' * 22
    $out.Add('')
    $out.Add('TIME BY TASK  (use these for your timesheet)')
    $out.Add('-' * 70)
    foreach ($t in @(Group-Seconds $act { param($r) $r.Task })) {
        $out.Add(('{0,9}  {1,8}   {2}' -f (Format-Dur $t.Sec), (Format-Hours $t.Sec), $t.Name))
        $apps = @(Group-Seconds $t.Rows { param($r) $r.Process } | Select-Object -First 4)
        $out.Add($pad + 'apps: ' + (($apps | ForEach-Object { '{0} {1}' -f $_.Name, (Format-Dur $_.Sec) }) -join ', '))
        foreach ($c in $chk) {
            if ($c.Note -and $c.PreviousTask -eq $t.Name) { $out.Add($pad + $c.Time.Substring(0, 5) + '  ' + $c.Note) }
        }
    }

    if ($chk.Count) {
        $out.Add('')
        $out.Add('CHECK-INS')
        $out.Add('-' * 70)
        foreach ($c in $chk) {
            $line = '{0}  {1}' -f $c.Time.Substring(0, 5), $c.Task
            if ($c.Note) { $line += '   (progress: ' + $c.Note + ')' }
            $out.Add($line)
        }
    }

    if ($act.Count) {
        $out.Add('')
        $out.Add('TOP WINDOWS')
        $out.Add('-' * 70)
        foreach ($w in @(Group-Seconds $act { param($r) '{0} | {1}' -f $r.Process, $r.Title } | Select-Object -First 15)) {
            $name = $w.Name
            if ($name.Length -gt 100) { $name = $name.Substring(0, 97) + '...' }
            $out.Add(('{0,9}  {1}' -f (Format-Dur $w.Sec), $name))
        }
    }
    return ($out -join "`r`n")
}

function Save-DaySummary([datetime]$Day) {
    $file = Join-Path $script:DataDir ('summary-{0}.txt' -f $Day.ToString('yyyy-MM-dd', $script:Inv))
    Get-DaySummary $Day | Set-Content -Path $file -Encoding UTF8
    return $file
}

# ---------------------------------------------------------------------- console mode
Import-BotConfig
if ($PrintSummary) {
    switch ($PrintSummary.ToLower()) {
        'today'     { $d = (Get-Date).Date }
        'yesterday' { $d = (Get-Date).Date.AddDays(-1) }
        default     { $d = [datetime]::ParseExact($PrintSummary, 'yyyy-MM-dd', $script:Inv) }
    }
    Get-DaySummary $d
    return
}

# ====================================================================== tray app

$created = $false
$script:Mutex = New-Object System.Threading.Mutex($true, 'Local\WorkLogBot_SingleInstance', [ref]$created)
if (-not $created) {
    [void][Windows.Forms.MessageBox]::Show('Work Log Bot is already running - look for the clock icon in the tray.', 'Work Log Bot')
    return
}

if (-not ('WorkLogNative' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public static class WorkLogNative {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder text, int count);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO info);

    public static int IdleSeconds() {
        LASTINPUTINFO l = new LASTINPUTINFO();
        l.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
        if (!GetLastInputInfo(ref l)) return 0;
        return (int)(unchecked((uint)Environment.TickCount - l.dwTime) / 1000);
    }
    public static string ForegroundTitle() {
        StringBuilder sb = new StringBuilder(512);
        GetWindowText(GetForegroundWindow(), sb, sb.Capacity);
        return sb.ToString();
    }
    public static uint ForegroundPid() {
        uint pid;
        GetWindowThreadProcessId(GetForegroundWindow(), out pid);
        return pid;
    }
}

// A top-most window that appears without stealing keyboard focus from what you are typing in.
public class QuietForm : Form {
    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get { CreateParams cp = base.CreateParams; cp.ExStyle |= 0x00000008; return cp; } // WS_EX_TOPMOST
    }
}
'@
}

[Windows.Forms.Application]::EnableVisualStyles()

function New-ClockIcon([Drawing.Color]$Color) {
    $bmp = New-Object Drawing.Bitmap 32, 32
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'
    $g.FillEllipse((New-Object Drawing.SolidBrush $Color), 1, 1, 30, 30)
    $pen = New-Object Drawing.Pen ([Drawing.Color]::White), 3
    $pen.StartCap = 'Round'; $pen.EndCap = 'Round'
    $g.DrawLine($pen, 16, 16, 16, 7)
    $g.DrawLine($pen, 16, 16, 23, 19)
    $g.Dispose()
    [Drawing.Icon]::FromHandle($bmp.GetHicon())
}

function Add-Ctl($Form, $Ctl, [int]$X, [int]$Y, [int]$W, [int]$H) {
    $Ctl.Location = New-Object Drawing.Point($X, $Y)
    $Ctl.Size = New-Object Drawing.Size($W, $H)
    $Form.Controls.Add($Ctl)
    return $Ctl
}

function New-Label([string]$Text) {
    $l = New-Object Windows.Forms.Label
    $l.Text = $Text
    $l.AutoEllipsis = $true
    return $l
}

function Get-ForegroundInfo {
    $title = [WorkLogNative]::ForegroundTitle()
    $procId = [WorkLogNative]::ForegroundPid()
    $name = '(unknown)'
    if ($procId) { try { $name = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { } }
    [pscustomobject]@{ Process = $name; Title = $title }
}

function Update-TrayText {
    $t = if ($script:Paused) { 'Work Log (paused)' }
         elseif ($script:CurrentTask) { 'Now: ' + $script:CurrentTask }
         else { 'Work Log - no task yet' }
    $script:MiNow.Text = $t.Replace('&', '&&')
    if ($t.Length -gt 63) { $t = $t.Substring(0, 60) + '...' }
    $script:Tray.Text = $t
    $script:Tray.Icon = if ($script:Paused) { $script:IconPaused } else { $script:IconActive }
}

# ---------------------------------------------------------------------- check-in popup

function Complete-CheckIn($State, [string]$Action) {
    if ($State.Done) { return }
    $State.Done = $true
    try {
        $now = Get-Date
        if ($State.Away -and $State.Away.Text.Trim()) {
            $label = $State.Away.Text.Trim()
            Add-Row 'activity' ([pscustomobject]@{
                Time = $State.AwayFrom.ToString('HH:mm:ss', $script:Inv); Seconds = $State.AwaySeconds
                Task = $label; Process = '(away from PC)'; Title = $label }) $State.AwayFrom
        }
        if ($Action -eq 'snooze') {
            $script:LastCheckIn = $now.AddMinutes(15 - [double]$script:Cfg.CheckInEveryMinutes)
            return
        }
        $task = $State.Task.Text.Trim()
        if (-not $task) { $task = $script:CurrentTask }
        $note = $State.Note.Text.Trim() -replace '\s*\r?\n\s*', '; '
        Add-Row 'checkins' ([pscustomobject]@{
            Time = $now.ToString('HH:mm:ss', $script:Inv); Task = $task
            PreviousTask = $script:CurrentTask; Note = $note })
        $script:CurrentTask = $task
        $script:LastCheckIn = $now
        Update-TrayText
    } catch { Write-BotLog "check-in failed: $($_.Exception.Message)" }
}

function Show-CheckIn {
    param([string]$Heading = 'Check-in', $AwayFrom = $null, [int]$AwaySeconds = 0)

    $open = $script:CheckInForm
    if ($open -and -not $open.IsDisposed) {
        # A popup is already waiting. Replace it only if we now also need to ask about away time.
        if ($AwaySeconds -le 0 -or $open.Tag.Away) { return }
        $open.Tag.Done = $true
        $open.Close()
    }

    $f = New-Object QuietForm
    $f.Text = "Work Log - $Heading"
    $f.FormBorderStyle = 'FixedDialog'
    $f.MaximizeBox = $false
    $f.MinimizeBox = $false
    $f.ShowInTaskbar = $false
    $f.Font = New-Object Drawing.Font('Segoe UI', 9)
    $f.Icon = $script:IconActive
    $f.StartPosition = 'Manual'
    $W = 380; $y = 12
    $state = @{ Away = $null; AwayFrom = $AwayFrom; AwaySeconds = $AwaySeconds; Done = $false; Task = $null; Note = $null }

    if ($AwaySeconds -gt 0) {
        $l = New-Label ('You were away {0} - {1} ({2}). What was it? (meeting, call, ...)  Leave empty if it was a break.' -f `
                $AwayFrom.ToString('HH:mm'), (Get-Date).ToString('HH:mm'), (Format-Dur $AwaySeconds))
        $l.AutoEllipsis = $false
        [void](Add-Ctl $f $l 12 $y $W 36); $y += 38
        $state.Away = Add-Ctl $f (New-Object Windows.Forms.TextBox) 12 $y $W 24; $y += 34
    }

    [void](Add-Ctl $f (New-Label 'What are you working on now?') 12 $y $W 18); $y += 20
    $cbo = New-Object Windows.Forms.ComboBox
    $cbo.DropDownStyle = 'DropDown'
    foreach ($t in @(Get-RecentTasks)) { if ($t) { [void]$cbo.Items.Add($t) } }
    $cbo.AutoCompleteMode = 'SuggestAppend'
    $cbo.AutoCompleteSource = 'ListItems'
    $state.Task = Add-Ctl $f $cbo 12 $y $W 24
    $cbo.Text = $script:CurrentTask
    $y += 34

    $noteText = if ($script:CurrentTask) { "Progress on '$($script:CurrentTask)'? (optional)" } else { 'Notes (optional)' }
    [void](Add-Ctl $f (New-Label $noteText) 12 $y $W 18); $y += 20
    $note = New-Object Windows.Forms.TextBox
    $note.Multiline = $true
    $state.Note = Add-Ctl $f $note 12 $y $W 52; $y += 62

    $btnSave = New-Object Windows.Forms.Button
    $btnSave.Text = 'Save'
    [void](Add-Ctl $f $btnSave (12 + $W - 200) $y 90 28)
    $btnSnooze = New-Object Windows.Forms.Button
    $btnSnooze.Text = 'Snooze 15 min'
    [void](Add-Ctl $f $btnSnooze (12 + $W - 105) $y 105 28)
    $y += 40

    $f.ClientSize = New-Object Drawing.Size(($W + 24), $y)
    $f.AcceptButton = $btnSave
    $f.CancelButton = $btnSnooze
    $f.Tag = $state
    $f.ActiveControl = if ($state.Away) { $state.Away } else { $cbo }

    $btnSave.add_Click({ $frm = $this.FindForm(); Complete-CheckIn $frm.Tag 'save'; $frm.Close() })
    $btnSnooze.add_Click({ $frm = $this.FindForm(); Complete-CheckIn $frm.Tag 'snooze'; $frm.Close() })
    $f.add_FormClosed({
        if (-not $this.Tag.Done) { Complete-CheckIn $this.Tag 'snooze' }
        if ($script:CheckInForm -eq $this) { $script:CheckInForm = $null }
    })

    $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $f.Location = New-Object Drawing.Point(($wa.Right - $f.Width - 12), ($wa.Bottom - $f.Height - 12))
    $script:CheckInForm = $f
    $f.Show()
    [System.Media.SystemSounds]::Asterisk.Play()
}

# ---------------------------------------------------------------------- summary window

function Show-Summary([datetime]$Day) {
    $open = $script:SummaryForm
    if ($open -and -not $open.IsDisposed) {
        $open.Tag.Picker.Value = $Day
        $open.Tag.Box.Text = Get-DaySummary $Day
        $open.WindowState = 'Normal'
        $open.Activate()
        return
    }
    $f = New-Object Windows.Forms.Form
    $f.Text = 'Work Log - Daily summary'
    $f.Size = New-Object Drawing.Size(820, 640)
    $f.StartPosition = 'CenterScreen'
    $f.Font = New-Object Drawing.Font('Segoe UI', 9)
    $f.Icon = $script:IconActive

    $picker = New-Object Windows.Forms.DateTimePicker
    $picker.Format = 'Long'
    $picker.MaxDate = (Get-Date).Date.AddDays(1)
    [void](Add-Ctl $f $picker 12 12 230 24)
    $btnCopy = New-Object Windows.Forms.Button;   $btnCopy.Text = 'Copy'
    $btnSave = New-Object Windows.Forms.Button;   $btnSave.Text = 'Save as .txt'
    $btnFolder = New-Object Windows.Forms.Button; $btnFolder.Text = 'Open data folder'
    [void](Add-Ctl $f $btnCopy 252 11 80 26)
    [void](Add-Ctl $f $btnSave 338 11 100 26)
    [void](Add-Ctl $f $btnFolder 444 11 120 26)

    $box = New-Object Windows.Forms.TextBox
    $box.Multiline = $true
    $box.ReadOnly = $true
    $box.BackColor = [Drawing.Color]::White
    $box.ScrollBars = 'Both'
    $box.WordWrap = $false
    $box.Font = New-Object Drawing.Font('Consolas', 10)
    [void](Add-Ctl $f $box 12 46 ($f.ClientSize.Width - 24) ($f.ClientSize.Height - 58))
    $box.Anchor = 'Top, Bottom, Left, Right'

    $f.Tag = @{ Picker = $picker; Box = $box }
    $picker.Value = $Day
    $box.Text = Get-DaySummary $Day

    $picker.add_ValueChanged({ $t = $this.FindForm().Tag; $t.Box.Text = Get-DaySummary $t.Picker.Value.Date })
    $btnCopy.add_Click({ [Windows.Forms.Clipboard]::SetText($this.FindForm().Tag.Box.Text) })
    $btnSave.add_Click({
        $file = Save-DaySummary $this.FindForm().Tag.Picker.Value.Date
        [void][Windows.Forms.MessageBox]::Show("Saved to`n$file", 'Work Log')
    })
    $btnFolder.add_Click({ Start-Process explorer.exe $script:DataDir })
    $f.add_FormClosed({ $script:SummaryForm = $null })

    $script:SummaryForm = $f
    $f.Show()
    $f.Activate()
}

# ---------------------------------------------------------------------- the clock tick

function Invoke-Tick {
    try {
        Save-PendingRows
        $now = Get-Date
        $idle = [WorkLogNative]::IdleSeconds()
        if ($idle -ge [double]$script:Cfg.IdleAfterMinutes * 60) {
            if (-not $script:IdleStart) { $script:IdleStart = $now.AddSeconds(-$idle) }
            return
        }

        $awayFrom = $null; $awaySec = 0
        if ($script:IdleStart) {
            $sec = [int]($now - $script:IdleStart).TotalSeconds
            if ($script:IdleStart.Date -eq $now.Date -and $sec -ge [double]$script:Cfg.AskAboutAwayAfterMinutes * 60) {
                $awayFrom = $script:IdleStart; $awaySec = $sec
            }
            $script:IdleStart = $null
        }
        if ($script:Paused) { return }

        $fg = Get-ForegroundInfo
        if ($fg.Process -ne 'LockApp') {
            Add-Row 'activity' ([pscustomobject]@{
                Time = $now.ToString('HH:mm:ss', $script:Inv); Seconds = [int]$script:Cfg.SampleEverySeconds
                Task = $script:CurrentTask; Process = $fg.Process; Title = $fg.Title })
        }

        $today = $now.ToString('yyyy-MM-dd', $script:Inv)
        if ($script:LastPromptDay -ne $today) {
            $script:LastPromptDay = $today
            Show-CheckIn 'Good morning' $awayFrom $awaySec
        } elseif ($awaySec -gt 0) {
            Show-CheckIn 'Welcome back' $awayFrom $awaySec
        } elseif (($now - $script:LastCheckIn).TotalMinutes -ge [double]$script:Cfg.CheckInEveryMinutes) {
            Show-CheckIn 'Check-in'
        }

        if ($now.TimeOfDay -ge $script:DayEnd -and $script:SummaryShownDay -ne $today) {
            $script:SummaryShownDay = $today
            [void](Save-DaySummary $now.Date)
            Show-Summary $now.Date
        }
    } catch { Write-BotLog "tick failed: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------------- start-up

$script:CurrentTask     = ''
$script:LastCheckIn     = Get-Date
$script:LastPromptDay   = ''
$script:SummaryShownDay = ''
$script:IdleStart       = $null
$script:Paused          = $false
$script:CheckInForm     = $null
$script:SummaryForm     = $null

$todayRows = @(Read-DayRows 'checkins' (Get-Date))
if ($todayRows.Count) {
    # Restarted during the day: carry on with the last task instead of saying good morning again.
    $last = $todayRows[-1]
    $script:CurrentTask = $last.Task
    $script:LastCheckIn = [datetime]::ParseExact((Get-Date).ToString('yyyy-MM-dd', $script:Inv) + ' ' + $last.Time, 'yyyy-MM-dd HH:mm:ss', $script:Inv)
    $script:LastPromptDay = (Get-Date).ToString('yyyy-MM-dd', $script:Inv)
}
if ((Get-Date).TimeOfDay -ge $script:DayEnd) { $script:SummaryShownDay = (Get-Date).ToString('yyyy-MM-dd', $script:Inv) }

$script:IconActive = New-ClockIcon ([Drawing.Color]::FromArgb(0, 120, 212))
$script:IconPaused = New-ClockIcon ([Drawing.Color]::FromArgb(140, 140, 140))

$script:Tray = New-Object Windows.Forms.NotifyIcon
$menu = New-Object Windows.Forms.ContextMenuStrip

$script:MiNow = $menu.Items.Add('Now: -')
$script:MiNow.Enabled = $false
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Check in now...');        $mi.add_Click({ Show-CheckIn 'Check-in' })
$mi.Font = New-Object Drawing.Font($mi.Font, [Drawing.FontStyle]::Bold)
$mi = $menu.Items.Add("Today's summary...");     $mi.add_Click({ Show-Summary (Get-Date).Date })
$mi = $menu.Items.Add("Yesterday's summary..."); $mi.add_Click({ Show-Summary (Get-Date).Date.AddDays(-1) })
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$script:MiPause = $menu.Items.Add('Pause tracking')
$script:MiPause.CheckOnClick = $true
$script:MiPause.add_Click({ $script:Paused = $script:MiPause.Checked; Update-TrayText })
$mi = $menu.Items.Add('Open data folder');       $mi.add_Click({ Start-Process explorer.exe $script:DataDir })
$mi = $menu.Items.Add('Edit settings...');       $mi.add_Click({ Start-Process notepad.exe $script:ConfigPath })
$mi = $menu.Items.Add('Reload settings');        $mi.add_Click({ Import-BotConfig; $script:Timer.Interval = [int]$script:Cfg.SampleEverySeconds * 1000 })
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Exit');                   $mi.add_Click({ $script:Tray.Visible = $false; [Windows.Forms.Application]::Exit() })

$script:Tray.ContextMenuStrip = $menu
$script:Tray.add_DoubleClick({ Show-CheckIn 'Check-in' })
$script:Tray.Visible = $true
Update-TrayText

$script:Timer = New-Object Windows.Forms.Timer
$script:Timer.Interval = [int]$script:Cfg.SampleEverySeconds * 1000
$script:Timer.add_Tick({ Invoke-Tick })
$script:Timer.Start()

# first tick shortly after start-up (shows the morning question right away)
$script:StartTimer = New-Object Windows.Forms.Timer
$script:StartTimer.Interval = 2000
$script:StartTimer.add_Tick({ $script:StartTimer.Stop(); Invoke-Tick })
$script:StartTimer.Start()

Write-BotLog 'started'
[Windows.Forms.Application]::Run((New-Object Windows.Forms.ApplicationContext))

$script:Timer.Stop()
Save-PendingRows
$script:Tray.Dispose()
$script:Mutex.ReleaseMutex()
Write-BotLog 'stopped'
