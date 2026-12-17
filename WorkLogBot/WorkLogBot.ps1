<#
    Work Log Bot - a small tray app that helps you fill your timesheet.

    * Asks what you are working on (morning, every few hours, after you come back from being away).
    * Quietly records which app/window is in front once a minute (skips idle time).
    * Saves each day as a JSON file:  data\yyyy-MM-dd.json
    * Serves a dashboard on this PC only:  http://localhost:8765/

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

$script:Inv          = [Globalization.CultureInfo]::InvariantCulture
$script:Utf8         = New-Object System.Text.UTF8Encoding($false)
$script:ConfigPath   = Join-Path $PSScriptRoot 'config.json'
$script:BreakPattern = '^(break|lunch|personal|away)\b'
$script:Day          = $null
$script:Dirty        = $false

# ====================================================================== config

function Import-BotConfig {
    $cfg = [ordered]@{
        CheckInEveryMinutes      = 120
        IdleAfterMinutes         = 5
        AskAboutAwayAfterMinutes = 20
        DayEndTime               = '18:00'
        OpenDashboardAtDayEnd    = $true
        DashboardPort            = 8765
        SampleEverySeconds       = 60
        DataFolder               = 'data'
    }
    $missing = $true
    if (Test-Path $script:ConfigPath) {
        try {
            $json = Get-Content $script:ConfigPath -Raw | ConvertFrom-Json
            $names = @($json.PSObject.Properties | ForEach-Object { $_.Name })
            foreach ($p in $json.PSObject.Properties) { if ($cfg.Contains($p.Name)) { $cfg[$p.Name] = $p.Value } }
            $missing = @($cfg.Keys | Where-Object { $names -notcontains $_ }).Count -gt 0
        } catch { $missing = $false }   # broken file: keep defaults, don't overwrite what the user wrote
    }
    if ($missing) { $cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8 }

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

# ====================================================================== storage: one JSON file per day

function Get-DayKey([datetime]$Date) { $Date.ToString('yyyy-MM-dd', $script:Inv) }
function Get-DayPath([string]$Key)   { Join-Path $script:DataDir ($Key + '.json') }

function Read-DayData([string]$Key, [switch]$ForWrite) {
    $day = [pscustomobject]@{
        date     = $Key
        checkins = New-Object System.Collections.ArrayList
        activity = New-Object System.Collections.ArrayList
    }
    $path = Get-DayPath $Key
    if (Test-Path $path) {
        try {
            $o = [IO.File]::ReadAllText($path, $script:Utf8) | ConvertFrom-Json
            foreach ($c in @($o.checkins)) { if ($c) { [void]$day.checkins.Add($c) } }
            foreach ($a in @($o.activity)) { if ($a) { [void]$day.activity.Add($a) } }
        } catch {
            Write-BotLog "could not read $path : $($_.Exception.Message)"
            if ($ForWrite) {
                # keep the unreadable file instead of overwriting it with an empty day
                Copy-Item $path ($path + '.unreadable-' + (Get-Date).ToString('HHmmss', $script:Inv))
            }
        }
    }
    return $day
}

function ConvertTo-DayJson($Day) {
    # one entry per line, so the file stays readable and diff-friendly
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('{"date":"' + $Day.date + '",')
    foreach ($name in 'checkins', 'activity') {
        [void]$sb.Append("`n`"$name`":[")
        $first = $true
        foreach ($item in $Day.$name) {
            [void]$sb.Append($(if ($first) { "`n  " } else { ",`n  " }))
            [void]$sb.Append((ConvertTo-Json -InputObject $item -Compress))
            $first = $false
        }
        [void]$sb.Append($(if ($name -eq 'checkins') { "`n]," } else { "`n]" }))
    }
    [void]$sb.Append("`n}`n")
    $sb.ToString()
}

function Save-DayData($Day) {
    $path = Get-DayPath $Day.date
    $tmp = $path + '.tmp'
    [IO.File]::WriteAllText($tmp, (ConvertTo-DayJson $Day), $script:Utf8)
    # [NullString]::Value, not $null: PowerShell would pass $null as "" and Replace would fail
    if (Test-Path $path) { [IO.File]::Replace($tmp, $path, [NullString]::Value) } else { [IO.File]::Move($tmp, $path) }
}

function Get-Today {
    $key = Get-DayKey (Get-Date)
    if (-not $script:Day -or $script:Day.date -ne $key) {
        if ($script:Day -and $script:Dirty) { Save-Today }
        $script:Day = Read-DayData $key -ForWrite
        $script:Dirty = $false
    }
    return $script:Day
}

function Save-Today {
    if (-not $script:Day -or -not $script:Dirty) { return }
    try {
        Save-DayData $script:Day
        $script:Dirty = $false
    } catch {
        Write-BotLog "save delayed: $($_.Exception.Message)"   # retried on the next tick
    }
}

function Add-ActivityTo($Day, [datetime]$Start, [int]$Seconds, [string]$Task, [string]$App, [string]$Title, [bool]$Away = $false) {
    # Back-to-back minutes on the same task + window are merged into one entry.
    $list = $Day.activity
    if (-not $Away -and $list.Count -gt 0) {
        $last = $list[$list.Count - 1]
        if (-not $last.away -and $last.task -ceq $Task -and $last.app -ceq $App -and $last.title -ceq $Title) {
            $lastEnd = [datetime]::ParseExact($Day.date + ' ' + $last.start, 'yyyy-MM-dd HH:mm:ss', $script:Inv).AddSeconds([int]$last.seconds)
            if ([math]::Abs(($Start - $lastEnd).TotalSeconds) -le [math]::Max(90, $Seconds * 1.5)) {
                $last.seconds = [int]$last.seconds + $Seconds
                return
            }
        }
    }
    [void]$list.Add([pscustomobject][ordered]@{
        start = $Start.ToString('HH:mm:ss', $script:Inv); seconds = $Seconds
        task = $Task; app = $App; title = $Title; away = $Away })
}

function Add-Activity([datetime]$Start, [int]$Seconds, [string]$Task, [string]$App, [string]$Title, [bool]$Away = $false) {
    Add-ActivityTo (Get-Today) $Start $Seconds $Task $App $Title $Away
    $script:Dirty = $true
    Save-Today
}

function Add-CheckInEntry([datetime]$Time, [string]$Task, [string]$PreviousTask, [string]$Note) {
    [void](Get-Today).checkins.Add([pscustomobject][ordered]@{
        time = $Time.ToString('HH:mm:ss', $script:Inv); task = $Task
        previousTask = $PreviousTask; note = $Note; noteFor = $(if ($Note) { $Task } else { '' }) })
    $script:Dirty = $true
    Save-Today
}

function Convert-LegacyCsv {
    # One-time upgrade: turn the old activity-/checkins-*.csv files into day JSON files.
    $files = @(Get-ChildItem $script:DataDir -File | Where-Object { $_.Name -match '^(activity|checkins|summary)-\d{4}-\d{2}-\d{2}\.(csv|txt)$' })
    if (-not $files.Count) { return }
    $legacy = Join-Path $script:DataDir 'old-csv'
    New-Item -ItemType Directory -Force $legacy | Out-Null
    $keys = $files | ForEach-Object { $_.Name -replace '^[a-z]+-(\d{4}-\d{2}-\d{2})\..*$', '$1' } | Sort-Object -Unique

    foreach ($key in $keys) {
        try {
            if (-not (Test-Path (Get-DayPath $key))) {
                $day = Read-DayData $key
                $actFile = Join-Path $script:DataDir "activity-$key.csv"
                if (Test-Path $actFile) {
                    $rows = foreach ($r in @(Import-Csv $actFile)) {
                        $away = $r.Process -eq '(away from PC)'
                        $t = [datetime]::ParseExact("$key $($r.Time)", 'yyyy-MM-dd HH:mm:ss', $script:Inv)
                        # old rows stored the end of each minute; away rows stored their start
                        $start = if ($away) { $t } else { $t.AddSeconds(-[int]$r.Seconds) }
                        [pscustomobject]@{ Start = $start; Row = $r; Away = $away }
                    }
                    foreach ($x in @($rows | Sort-Object Start)) {
                        $app = if ($x.Away) { '' } else { $x.Row.Process }
                        Add-ActivityTo $day $x.Start ([int]$x.Row.Seconds) $x.Row.Task $app $x.Row.Title $x.Away
                    }
                }
                $chkFile = Join-Path $script:DataDir "checkins-$key.csv"
                if (Test-Path $chkFile) {
                    foreach ($c in @(Import-Csv $chkFile)) {
                        # old notes described the task you were on before the check-in
                        [void]$day.checkins.Add([pscustomobject][ordered]@{
                            time = $c.Time; task = $c.Task; previousTask = $c.PreviousTask
                            note = $c.Note; noteFor = $(if ($c.Note) { $c.PreviousTask } else { '' }) })
                    }
                }
                Save-DayData $day
            }
            Get-ChildItem $script:DataDir -File | Where-Object { $_.Name -match "^(activity|checkins|summary)-$key\.(csv|txt)$" } |
                Move-Item -Destination $legacy -Force
            Write-BotLog "converted $key to JSON"
        } catch {
            Write-BotLog "could not convert $key : $($_.Exception.Message)"
        }
    }
}

function Get-RecentTasks {
    $seen = @{}
    $list = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt 14; $i++) {
        $day = if ($i -eq 0) { Get-Today } else { Read-DayData (Get-DayKey ((Get-Date).Date.AddDays(-$i))) }
        for ($j = $day.checkins.Count - 1; $j -ge 0; $j--) {
            $t = $day.checkins[$j].task
            if ($t -and -not $seen.ContainsKey($t) -and $t -notmatch $script:BreakPattern) {
                $seen[$t] = 1
                $list.Add($t)
            }
        }
    }
    return $list | Select-Object -First 20
}

# ====================================================================== text summary (console)

function Format-Dur([double]$Seconds) {
    $m = [int][math]::Round($Seconds / 60)
    '{0}h {1:00}m' -f [math]::Floor($m / 60), ($m % 60)
}

function Format-Hours([double]$Seconds) {
    '{0:0.00} h' -f ([math]::Round($Seconds / 900) / 4)   # nearest quarter hour
}

function Group-Seconds($Rows, [scriptblock]$Key) {
    $h = @{}
    foreach ($r in $Rows) {
        $k = [string](& $Key $r)
        if (-not $k) { $k = '(no task given)' }
        if (-not $h.ContainsKey($k)) {
            $h[$k] = [pscustomobject]@{ Name = $k; Sec = 0; Rows = (New-Object System.Collections.ArrayList) }
        }
        $h[$k].Sec += [int]$r.seconds
        [void]$h[$k].Rows.Add($r)
    }
    $h.Values | Sort-Object Sec -Descending
}

function Get-DaySummary([datetime]$Date) {
    $day = Read-DayData (Get-DayKey $Date)
    $act = @($day.activity | Sort-Object start)
    $chk = @($day.checkins)
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('Work summary - ' + $Date.ToString('dddd, dd MMM yyyy'))
    $out.Add('')
    if ($act.Count -eq 0 -and $chk.Count -eq 0) {
        $out.Add('Nothing recorded for this day.')
        return ($out -join "`r`n")
    }

    $total = 0; $work = 0; $lastEnd = [TimeSpan]::Zero
    foreach ($r in $act) {
        $s = [int]$r.seconds
        $total += $s
        if ($r.task -notmatch $script:BreakPattern) { $work += $s }
        $end = [TimeSpan]::Parse($r.start, $script:Inv).Add([TimeSpan]::FromSeconds($s))
        if ($end -gt $lastEnd) { $lastEnd = $end }
    }
    if ($act.Count) { $out.Add(('Day span   : {0} - {1:hh\:mm}' -f $act[0].start.Substring(0, 5), $lastEnd)) }
    $out.Add(('Work time  : {0}  ({1})' -f (Format-Dur $work), (Format-Hours $work)))
    if ($total -ne $work) { $out.Add(('Breaks     : {0}' -f (Format-Dur ($total - $work)))) }

    $pad = ' ' * 22
    $out.Add('')
    $out.Add('TIME BY TASK  (use these for your timesheet)')
    $out.Add('-' * 70)
    foreach ($t in @(Group-Seconds $act { param($r) $r.task })) {
        $out.Add(('{0,9}  {1,8}   {2}' -f (Format-Dur $t.Sec), (Format-Hours $t.Sec), $t.Name))
        $apps = @(Group-Seconds $t.Rows { param($r) if ($r.away) { '(away from PC)' } else { $r.app } } | Select-Object -First 4)
        $out.Add($pad + 'apps: ' + (($apps | ForEach-Object { '{0} {1}' -f $_.Name, (Format-Dur $_.Sec) }) -join ', '))
        foreach ($c in $chk) {
            if ($c.note -and $c.noteFor -eq $t.Name) { $out.Add($pad + $c.time.Substring(0, 5) + '  ' + $c.note) }
        }
    }

    if ($chk.Count) {
        $out.Add('')
        $out.Add('CHECK-INS')
        $out.Add('-' * 70)
        foreach ($c in $chk) {
            $line = '{0}  {1}' -f $c.time.Substring(0, 5), $c.task
            if ($c.note) { $line += '   (note: ' + $c.note + ')' }
            $out.Add($line)
        }
    }
    return ($out -join "`r`n")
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

if (-not ('WorkLogServer' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Text.RegularExpressions;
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

// Tiny read-only web server for the dashboard. Listens on localhost only, on its own thread.
public static class WorkLogServer {
    static HttpListener listener;
    static string dashboardFile, dataDir;
    static readonly Regex DayRx = new Regex(@"^\d{4}-\d{2}-\d{2}$");
    public static int Port;

    public static int Start(int firstPort, string dashboard, string data) {
        dashboardFile = dashboard; dataDir = data;
        for (int p = firstPort; p < firstPort + 10 && listener == null; p++) {
            HttpListener l = new HttpListener();
            l.Prefixes.Add("http://localhost:" + p + "/");
            try { l.Start(); listener = l; Port = p; } catch { l.Close(); }
        }
        if (listener == null) return 0;
        Thread t = new Thread(Loop);
        t.IsBackground = true;
        t.Start();
        return Port;
    }

    public static void Stop() { try { if (listener != null) listener.Close(); } catch { } }

    static void Loop() {
        while (true) {
            HttpListenerContext ctx;
            try { ctx = listener.GetContext(); } catch { return; }
            try { Handle(ctx); } catch { try { ctx.Response.Abort(); } catch { } }
        }
    }

    static void Handle(HttpListenerContext ctx) {
        string path = ctx.Request.Url.AbsolutePath;
        if (path == "/" || path == "/index.html") {
            Send(ctx, 200, "text/html; charset=utf-8", ReadShared(dashboardFile));
        } else if (path == "/api/days") {
            StringBuilder sb = new StringBuilder("[");
            string[] files = Directory.GetFiles(dataDir, "*.json");
            Array.Sort(files);
            foreach (string f in files) {
                string name = Path.GetFileNameWithoutExtension(f);
                if (!DayRx.IsMatch(name)) continue;
                if (sb.Length > 1) sb.Append(',');
                sb.Append('"').Append(name).Append('"');
            }
            sb.Append(']');
            Send(ctx, 200, "application/json", Encoding.UTF8.GetBytes(sb.ToString()));
        } else if (path.StartsWith("/api/day/")) {
            string key = path.Substring(9);
            string file = Path.Combine(dataDir, key + ".json");
            if (!DayRx.IsMatch(key) || !File.Exists(file)) { Send(ctx, 404, "application/json", Encoding.UTF8.GetBytes("null")); return; }
            Send(ctx, 200, "application/json", ReadShared(file));
        } else {
            Send(ctx, 404, "text/plain", Encoding.UTF8.GetBytes("Not found"));
        }
    }

    static byte[] ReadShared(string file) {
        for (int i = 0; ; i++) {
            try {
                using (FileStream fs = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                using (MemoryStream ms = new MemoryStream()) { fs.CopyTo(ms); return ms.ToArray(); }
            } catch (IOException) { if (i >= 5) throw; Thread.Sleep(50); }
        }
    }

    static void Send(HttpListenerContext ctx, int code, string type, byte[] body) {
        ctx.Response.StatusCode = code;
        ctx.Response.ContentType = type;
        ctx.Response.Headers["Cache-Control"] = "no-store";
        ctx.Response.ContentLength64 = body.Length;
        ctx.Response.OutputStream.Write(body, 0, body.Length);
        ctx.Response.Close();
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

function Open-Dashboard([string]$Key) {
    if (-not $script:DashboardUrl) {
        [void][Windows.Forms.MessageBox]::Show('The dashboard could not start. See data\bot.log for details.', 'Work Log')
        return
    }
    $url = $script:DashboardUrl
    if ($Key) { $url += '#' + $Key }
    Start-Process $url
}

# ---------------------------------------------------------------------- check-in popup

function Complete-CheckIn($State, [string]$Action) {
    if ($State.Done) { return }
    $State.Done = $true
    try {
        $now = Get-Date
        if ($State.Away -and $State.Away.Text.Trim()) {
            $label = $State.Away.Text.Trim()
            Add-Activity $State.AwayFrom $State.AwaySeconds $label '' $label $true
        }
        if ($Action -eq 'snooze') {
            $script:LastCheckIn = $now.AddMinutes(15 - [double]$script:Cfg.CheckInEveryMinutes)
            return
        }
        $task = $State.Task.Text.Trim()
        if (-not $task) { $task = $script:CurrentTask }
        $note = $State.Note.Text.Trim() -replace '\s*\r?\n\s*', '; '
        Add-CheckInEntry $now $task $script:CurrentTask $note
        $script:CurrentTask = $task
        $script:LastCheckIn = $now
        Update-TrayText
    } catch { Write-BotLog "check-in failed: $($_.Exception.Message)" }
}

function Update-NoteLabel($State) {
    if (-not $State -or -not $State.NoteLabel) { return }
    $t = $State.Task.Text.Trim()
    $State.NoteLabel.Text =
        if (-not $t) { 'Notes (optional)' }
        elseif ($t -eq $script:CurrentTask) { "Progress on '$t' since last check-in? (optional)" }
        else { "Notes on '$t' (optional)" }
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
    $state = @{ Away = $null; AwayFrom = $AwayFrom; AwaySeconds = $AwaySeconds; Done = $false; Task = $null; Note = $null; NoteLabel = $null }
    $f.Tag = $state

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
    $y += 34

    # The notes label follows the task in the box: "progress on" when it is the same task,
    # "notes on" when you switched to something new.
    $state.NoteLabel = Add-Ctl $f (New-Label '') 12 $y $W 18; $y += 20
    $note = New-Object Windows.Forms.TextBox
    $note.Multiline = $true
    $state.Note = Add-Ctl $f $note 12 $y $W 52; $y += 62
    $cbo.add_TextChanged({ Update-NoteLabel $this.FindForm().Tag })
    $cbo.Text = $script:CurrentTask
    Update-NoteLabel $state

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

# ---------------------------------------------------------------------- the clock tick

function Invoke-Tick {
    try {
        Save-Today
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
            $sample = [int]$script:Cfg.SampleEverySeconds
            Add-Activity $now.AddSeconds(-$sample) $sample $script:CurrentTask $fg.Process $fg.Title
        }

        $today = Get-DayKey $now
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
            if ($script:Cfg.OpenDashboardAtDayEnd -and $script:DashboardUrl) {
                Open-Dashboard $today
            } else {
                $script:Tray.ShowBalloonTip(10000, 'Work Log', 'Your day summary is ready. Right-click the clock icon > Open dashboard.', 'Info')
            }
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
$script:DashboardUrl    = $null

Convert-LegacyCsv

$todayData = Get-Today
if ($todayData.checkins.Count) {
    # Restarted during the day: carry on with the last task instead of saying good morning again.
    $last = $todayData.checkins[$todayData.checkins.Count - 1]
    $script:CurrentTask = $last.task
    $script:LastCheckIn = [datetime]::ParseExact($todayData.date + ' ' + $last.time, 'yyyy-MM-dd HH:mm:ss', $script:Inv)
    $script:LastPromptDay = $todayData.date
}
if ((Get-Date).TimeOfDay -ge $script:DayEnd) { $script:SummaryShownDay = Get-DayKey (Get-Date) }

try {
    $port = [WorkLogServer]::Start([int]$script:Cfg.DashboardPort, (Join-Path $PSScriptRoot 'dashboard.html'), $script:DataDir)
    if ($port) { $script:DashboardUrl = "http://localhost:$port/" } else { Write-BotLog 'dashboard: no free port' }
} catch { Write-BotLog "dashboard failed: $($_.Exception.Message)" }

$script:IconActive = New-ClockIcon ([Drawing.Color]::FromArgb(0, 120, 212))
$script:IconPaused = New-ClockIcon ([Drawing.Color]::FromArgb(140, 140, 140))

$script:Tray = New-Object Windows.Forms.NotifyIcon
$menu = New-Object Windows.Forms.ContextMenuStrip

$script:MiNow = $menu.Items.Add('Now: -')
$script:MiNow.Enabled = $false
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Check in now...');      $mi.add_Click({ Show-CheckIn 'Check-in' })
$mi.Font = New-Object Drawing.Font($mi.Font, [Drawing.FontStyle]::Bold)
$mi = $menu.Items.Add('Open dashboard');       $mi.add_Click({ Open-Dashboard '' })
$mi = $menu.Items.Add('Copy dashboard link');  $mi.add_Click({ if ($script:DashboardUrl) { [Windows.Forms.Clipboard]::SetText($script:DashboardUrl) } })
if ($script:DashboardUrl) { $mi.ToolTipText = $script:DashboardUrl }
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$script:MiPause = $menu.Items.Add('Pause tracking')
$script:MiPause.CheckOnClick = $true
$script:MiPause.add_Click({ $script:Paused = $script:MiPause.Checked; Update-TrayText })
$mi = $menu.Items.Add('Open data folder');     $mi.add_Click({ Start-Process explorer.exe $script:DataDir })
$mi = $menu.Items.Add('Edit settings...');     $mi.add_Click({ Start-Process notepad.exe $script:ConfigPath })
$mi = $menu.Items.Add('Reload settings');      $mi.add_Click({ Import-BotConfig; $script:Timer.Interval = [int]$script:Cfg.SampleEverySeconds * 1000 })
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Exit');                 $mi.add_Click({ $script:Tray.Visible = $false; [Windows.Forms.Application]::Exit() })

$script:Tray.ContextMenuStrip = $menu
$script:Tray.add_DoubleClick({ Show-CheckIn 'Check-in' })
$script:Tray.add_BalloonTipClicked({ Open-Dashboard '' })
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

Write-BotLog "started, dashboard at $script:DashboardUrl"
[Windows.Forms.Application]::Run((New-Object Windows.Forms.ApplicationContext))

$script:Timer.Stop()
Save-Today
[WorkLogServer]::Stop()
$script:Tray.Dispose()
$script:Mutex.ReleaseMutex()
Write-BotLog 'stopped'
