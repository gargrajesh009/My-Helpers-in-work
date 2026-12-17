<#
    Work Log Bot - a small tray app that helps you fill your timesheet.

    * Asks what you are working on (morning, every few hours, after you come back from being away).
    * Quietly records which app/window is in front once a minute (skips idle time).
    * Focus timer: pick 25/45/60/90 minutes; check-ins wait until it ends.
    * Saves each day as a JSON file:  data\yyyy-MM-dd.json
    * Serves a dashboard on this PC only:  http://localhost:8765/

    Usage:
      powershell -ExecutionPolicy Bypass -File WorkLogBot.ps1                     # run the tray bot
      powershell -ExecutionPolicy Bypass -File WorkLogBot.ps1 -PrintSummary today # print a summary (today|yesterday|yyyy-MM-dd)
#>
param(
    [string]$PrintSummary,
    [string]$DataFolder,
    [switch]$Quiet          # used at start-up: exit silently if the bot is already running
)

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:Inv          = [Globalization.CultureInfo]::InvariantCulture
$script:Utf8         = New-Object System.Text.UTF8Encoding($false)
$script:ConfigPath   = Join-Path $PSScriptRoot 'config.json'
$script:BreakPattern = '^(break|lunch|personal|away)\b'
$script:Day          = $null
$script:Dirty        = $false
$script:Mid          = [string][char]0x00B7   # middle dot
$script:EnDash       = [string][char]0x2013

# ====================================================================== config

function Import-BotConfig {
    $cfg = [ordered]@{
        CheckInEveryMinutes      = 120
        IdleAfterMinutes         = 5
        AskAboutAwayAfterMinutes = 20
        DayEndTime               = '18:00'
        OpenDashboardAtDayEnd    = $true
        DashboardPort            = 8765
        FocusMinutes             = @(25, 45, 60, 90)
        CheckInExpanded          = $false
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

    $focus = @(@($cfg.FocusMinutes) | ForEach-Object { [int]$_ } | Where-Object { $_ -gt 0 -and $_ -le 480 })
    if (-not $focus.Count) { $focus = @(25, 45, 60, 90) }

    $script:Cfg          = $cfg
    $script:DataDir      = $dir
    $script:DayEnd       = $dayEnd
    $script:FocusChoices = $focus
}

function Save-BotConfig {
    try { $script:Cfg | ConvertTo-Json | Set-Content -Path $script:ConfigPath -Encoding UTF8 } catch { Write-BotLog "could not save settings: $($_.Exception.Message)" }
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
        focus    = New-Object System.Collections.ArrayList
        activity = New-Object System.Collections.ArrayList
    }
    $path = Get-DayPath $Key
    if (Test-Path $path) {
        try {
            $o = [IO.File]::ReadAllText($path, $script:Utf8) | ConvertFrom-Json
            foreach ($name in 'checkins', 'focus', 'activity') {
                foreach ($x in @($o.$name)) { if ($x) { [void]$day.$name.Add($x) } }
            }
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
    $names = 'checkins', 'focus', 'activity'
    foreach ($name in $names) {
        [void]$sb.Append("`n`"$name`":[")
        $first = $true
        foreach ($item in $Day.$name) {
            [void]$sb.Append($(if ($first) { "`n  " } else { ",`n  " }))
            [void]$sb.Append((ConvertTo-Json -InputObject $item -Compress))
            $first = $false
        }
        [void]$sb.Append($(if ($name -ne $names[-1]) { "`n]," } else { "`n]" }))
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

function Add-FocusEntry([datetime]$Start, [int]$PlannedMinutes, [int]$Seconds, [string]$Task, [bool]$Completed) {
    [void](Get-Today).focus.Add([pscustomobject][ordered]@{
        start = $Start.ToString('HH:mm:ss', $script:Inv); plannedMinutes = $PlannedMinutes
        seconds = $Seconds; task = $Task; completed = $Completed })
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
    if ($day.focus.Count) {
        $fs = 0; foreach ($f in $day.focus) { $fs += [int]$f.seconds }
        $out.Add(('Focus      : {0} in {1} session(s)' -f (Format-Dur $fs), $day.focus.Count))
    }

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

# ====================================================================== modern UI (WPF)

function Get-Theme($ForceLight = $null) {
    $light = $true
    try { $light = [int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction Stop).AppsUseLightTheme -ne 0 } catch { }
    if ($null -ne $ForceLight) { $light = [bool]$ForceLight }
    $accent = if ($light) { '#0067C0' } else { '#4CC2FF' }
    try {
        # Windows accent colour, stored as 0xAABBGGRR
        $b = [BitConverter]::GetBytes([int64](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\DWM' -ErrorAction Stop).AccentColor)
        $accent = '#{0:X2}{1:X2}{2:X2}' -f $b[0], $b[1], $b[2]
    } catch { }
    $r = [Convert]::ToInt32($accent.Substring(1, 2), 16); $g = [Convert]::ToInt32($accent.Substring(3, 2), 16); $bl = [Convert]::ToInt32($accent.Substring(5, 2), 16)
    $onAccent = if ((0.299 * $r + 0.587 * $g + 0.114 * $bl) / 255 -gt 0.6) { '#000000' } else { '#FFFFFF' }
    $hex = $accent.Substring(1)
    if ($light) {
        @{ Card = '#FAFAFA'; CardBorder = '#1A000000'; Text = '#1A1A1A'; Text2 = '#616161'; InputBg = '#FFFFFF'; InputBorder = '#D4D4D4'
           ChipBg = '#FFFFFF'; Hover = '#0D000000'; Track = '#E3E3E3'; Accent = $accent; OnAccent = $onAccent; AccentSoft = "#1F$hex"; Shadow = '0.22' }
    } else {
        @{ Card = '#2B2B2B'; CardBorder = '#26FFFFFF'; Text = '#F3F3F3'; Text2 = '#ADADAD'; InputBg = '#1F1F1F'; InputBorder = '#3D3D3D'
           ChipBg = '#363636'; Hover = '#14FFFFFF'; Track = '#404040'; Accent = $accent; OnAccent = $onAccent; AccentSoft = "#33$hex"; Shadow = '0.5' }
    }
}

function Get-StyleXaml {
@'
<Window.Resources>
  <Style x:Key="Label" TargetType="TextBlock">
    <Setter Property="FontSize" Value="12"/><Setter Property="FontWeight" Value="SemiBold"/>
    <Setter Property="Foreground" Value="{{Text2}}"/><Setter Property="TextTrimming" Value="CharacterEllipsis"/>
  </Style>
  <Style x:Key="Hint" TargetType="TextBlock">
    <Setter Property="FontSize" Value="13"/><Setter Property="Foreground" Value="{{Text2}}"/>
    <Setter Property="Margin" Value="12,8,12,0"/><Setter Property="IsHitTestVisible" Value="False"/>
    <Setter Property="Padding" Value="0"/>
    <Setter Property="VerticalAlignment" Value="Top"/><Setter Property="TextTrimming" Value="CharacterEllipsis"/>
  </Style>
  <Style x:Key="Input" TargetType="TextBox">
    <Setter Property="Background" Value="{{InputBg}}"/><Setter Property="Foreground" Value="{{Text}}"/>
    <Setter Property="BorderBrush" Value="{{InputBorder}}"/><Setter Property="CaretBrush" Value="{{Text}}"/>
    <Setter Property="FontSize" Value="13"/><Setter Property="Padding" Value="9,7"/>
    <Setter Property="Template"><Setter.Value>
      <ControlTemplate TargetType="TextBox">
        <Border x:Name="b" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" VerticalAlignment="Stretch"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True">
            <Setter TargetName="b" Property="BorderBrush" Value="{{Accent}}"/>
            <Setter TargetName="b" Property="BorderThickness" Value="1,1,1,2"/>
          </Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value></Setter>
  </Style>
  <Style x:Key="Btn" TargetType="Button">
    <Setter Property="Cursor" Value="Hand"/><Setter Property="FontSize" Value="13"/>
    <Setter Property="Padding" Value="14,6"/><Setter Property="MinHeight" Value="32"/>
    <Setter Property="Foreground" Value="{{Text}}"/><Setter Property="Background" Value="{{ChipBg}}"/>
    <Setter Property="BorderBrush" Value="{{InputBorder}}"/><Setter Property="FocusVisualStyle" Value="{x:Null}"/>
    <Setter Property="Template"><Setter.Value>
      <ControlTemplate TargetType="Button">
        <Grid>
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6"/>
          <Border x:Name="hover" Background="{{Hover}}" CornerRadius="6" Opacity="0"/>
          <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="hover" Property="Opacity" Value="1"/></Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter Property="Opacity" Value="0.75"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value></Setter>
  </Style>
  <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="Background" Value="{{Accent}}"/><Setter Property="BorderBrush" Value="{{Accent}}"/>
    <Setter Property="Foreground" Value="{{OnAccent}}"/><Setter Property="FontWeight" Value="SemiBold"/>
  </Style>
  <Style x:Key="Chip" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="FontSize" Value="12"/><Setter Property="Padding" Value="11,3"/>
    <Setter Property="MinHeight" Value="28"/><Setter Property="Margin" Value="0,0,6,6"/>
    <Setter Property="Template"><Setter.Value>
      <ControlTemplate TargetType="Button">
        <Grid>
          <Border Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="14"/>
          <Border x:Name="hover" Background="{{Hover}}" CornerRadius="14" Opacity="0"/>
          <ContentPresenter Margin="{TemplateBinding Padding}" HorizontalAlignment="Center" VerticalAlignment="Center"/>
        </Grid>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="hover" Property="Opacity" Value="1"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate>
    </Setter.Value></Setter>
  </Style>
  <Style x:Key="Ghost" TargetType="Button" BasedOn="{StaticResource Btn}">
    <Setter Property="Background" Value="Transparent"/><Setter Property="BorderBrush" Value="Transparent"/>
    <Setter Property="Foreground" Value="{{Text2}}"/><Setter Property="Padding" Value="0"/>
    <Setter Property="Width" Value="30"/><Setter Property="MinHeight" Value="30"/><Setter Property="FontSize" Value="11"/>
  </Style>
</Window.Resources>
'@
}

function Get-WindowXaml([string]$Width, [string]$Body) {
    $head = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize"
        Topmost="True" ShowInTaskbar="False" ShowActivated="False" SizeToContent="Height" Width="{{Width}}"
        FontFamily="Segoe UI Variable Text, Segoe UI" UseLayoutRounding="True" TextOptions.TextFormattingMode="Display">
'@
    $card = @'
  <Border x:Name="Card" Margin="16" CornerRadius="10" Background="{{Card}}" BorderBrush="{{CardBorder}}" BorderThickness="1">
    <Border.Effect><DropShadowEffect BlurRadius="28" ShadowDepth="6" Direction="270" Opacity="{{Shadow}}"/></Border.Effect>
'@
    $head.Replace('{{Width}}', $Width) + (Get-StyleXaml) + $card + $Body + "`n  </Border>`n</Window>"
}

function Get-CheckInXaml {
    Get-WindowXaml '440' @'
    <StackPanel Margin="18,14,18,18">
      <Grid x:Name="Header" Background="Transparent">
        <Grid.ColumnDefinitions><ColumnDefinition Width="Auto"/><ColumnDefinition/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <Grid Width="30" Height="30" VerticalAlignment="Center">
          <Ellipse Fill="{{Accent}}"/>
          <Path Data="M15,15 L15,8.5 M15,15 L19.8,17.2" Stroke="{{OnAccent}}" StrokeThickness="2.2" StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
        </Grid>
        <StackPanel Grid.Column="1" Margin="10,0,0,0" VerticalAlignment="Center">
          <TextBlock x:Name="Title" FontSize="14" FontWeight="SemiBold" Foreground="{{Text}}" TextTrimming="CharacterEllipsis"/>
          <TextBlock x:Name="Subtitle" FontSize="11" Foreground="{{Text2}}" Margin="0,1,0,0" TextTrimming="CharacterEllipsis"/>
        </StackPanel>
        <Button x:Name="ExpandBtn" Grid.Column="2" Style="{StaticResource Ghost}" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="12" VerticalAlignment="Top"/>
        <Button x:Name="CloseBtn" Grid.Column="3" Style="{StaticResource Ghost}" Content="&#x2715;" ToolTip="Snooze 15 minutes" VerticalAlignment="Top"/>
      </Grid>

      <Border x:Name="AwayPanel" Visibility="Collapsed" Margin="0,16,0,0" CornerRadius="8" Background="{{AccentSoft}}" Padding="12,10">
        <StackPanel>
          <TextBlock x:Name="AwayText" TextWrapping="Wrap" Foreground="{{Text}}" FontSize="13"/>
          <Grid Margin="0,8,0,0">
            <TextBox x:Name="AwayBox" Style="{StaticResource Input}"/>
            <TextBlock x:Name="AwayHint" Style="{StaticResource Hint}" Text="e.g. Sprint planning, or empty for a break"/>
          </Grid>
        </StackPanel>
      </Border>

      <TextBlock Text="What are you working on?" Style="{StaticResource Label}" Margin="0,14,0,6"/>
      <Grid>
        <TextBox x:Name="TaskBox" Style="{StaticResource Input}"/>
        <TextBlock x:Name="TaskHint" Style="{StaticResource Hint}" Text="Type a task"/>
      </Grid>

      <!-- shown only in the expanded view -->
      <StackPanel x:Name="Extra">
        <WrapPanel x:Name="Recent" Margin="0,8,0,0"/>
        <TextBlock x:Name="NoteLabel" Style="{StaticResource Label}" Margin="0,8,0,6"/>
        <TextBox x:Name="NoteBox" Style="{StaticResource Input}" Height="60" TextWrapping="Wrap" VerticalScrollBarVisibility="Auto"/>
        <StackPanel x:Name="FocusRow">
          <TextBlock Text="Start a focus timer?" Style="{StaticResource Label}" Margin="0,14,0,6"/>
          <WrapPanel x:Name="FocusChips"/>
        </StackPanel>
      </StackPanel>

      <Grid Margin="0,14,0,0">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <TextBlock x:Name="KeyHint" Text="Enter to save  &#xB7;  Esc to snooze" FontSize="11" Foreground="{{Text2}}" VerticalAlignment="Center"/>
        <Button x:Name="SnoozeBtn" Grid.Column="1" Content="Snooze 15 min" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
        <Button x:Name="SaveBtn" Grid.Column="2" Content="Save" Style="{StaticResource Primary}" MinWidth="84" IsDefault="True"/>
      </Grid>
    </StackPanel>
'@
}

function Get-FocusXaml {
    Get-WindowXaml '372' @'
    <StackPanel Margin="18,14,18,18">
      <Grid x:Name="Header" Background="Transparent">
        <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Ellipse x:Name="Dot" Width="8" Height="8" Fill="{{Accent}}" Margin="0,0,8,0" VerticalAlignment="Center"/>
          <TextBlock x:Name="Mode" FontSize="11" FontWeight="Bold" Foreground="{{Text2}}" VerticalAlignment="Center"/>
        </StackPanel>
        <Button x:Name="HideBtn" Grid.Column="1" Style="{StaticResource Ghost}" Content="&#x2013;" FontSize="14" ToolTip="Hide (the timer keeps running; open it again from the tray menu)"/>
      </Grid>
      <TextBlock x:Name="Task" FontSize="13" Foreground="{{Text2}}" TextTrimming="CharacterEllipsis" Margin="0,6,0,0"/>
      <TextBlock x:Name="Time" FontSize="46" FontWeight="SemiBold" Foreground="{{Text}}" Margin="0,0,0,8" Typography.NumeralAlignment="Tabular"/>
      <Grid x:Name="Track" Height="6">
        <Grid.ColumnDefinitions><ColumnDefinition x:Name="ColDone" Width="0*"/><ColumnDefinition x:Name="ColLeft" Width="1*"/></Grid.ColumnDefinitions>
        <Border Grid.ColumnSpan="2" CornerRadius="3" Background="{{Track}}"/>
        <Border x:Name="Fill" CornerRadius="3" Background="{{Accent}}"/>
      </Grid>
      <Border x:Name="Reminder" Margin="0,14,0,0" CornerRadius="8" Background="{{AccentSoft}}" Padding="12,8,4,8">
        <Grid>
          <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
          <TextBlock x:Name="ReminderText" TextWrapping="Wrap" FontSize="12" Foreground="{{Text}}" VerticalAlignment="Center"/>
          <Button x:Name="ReminderClose" Grid.Column="1" Style="{StaticResource Ghost}" Content="&#x2715;" FontSize="9" Width="24" MinHeight="24" VerticalAlignment="Top"/>
        </Grid>
      </Border>
      <StackPanel x:Name="RunButtons" Orientation="Horizontal" Margin="0,14,0,0">
        <Button x:Name="PauseBtn" Content="Pause" Style="{StaticResource Btn}" Margin="0,0,8,0" MinWidth="80"/>
        <Button x:Name="PlusBtn" Content="+5 min" Style="{StaticResource Btn}" Margin="0,0,8,0"/>
        <Button x:Name="StopBtn" Content="Stop" Style="{StaticResource Btn}"/>
      </StackPanel>
      <StackPanel x:Name="DoneButtons" Orientation="Horizontal" Margin="0,14,0,0" Visibility="Collapsed">
        <Button x:Name="BreakBtn" Content="5 min break" Style="{StaticResource Btn}" Padding="12,6" Margin="0,0,8,0"/>
        <Button x:Name="AgainBtn" Content="Focus again" Style="{StaticResource Primary}" Padding="12,6" Margin="0,0,8,0"/>
        <Button x:Name="CloseBtn" Content="Close" Style="{StaticResource Btn}" Padding="12,6"/>
      </StackPanel>
    </StackPanel>
'@
}

function New-WpfWindow([string]$Xaml, [string[]]$Names) {
    if (-not $script:Theme) { $script:Theme = Get-Theme }
    foreach ($k in $script:Theme.Keys) { $Xaml = $Xaml.Replace('{{' + $k + '}}', $script:Theme[$k]) }
    $win = [Windows.Markup.XamlReader]::Parse($Xaml)
    try { [System.Windows.Forms.Integration.ElementHost]::EnableModelessKeyboardInterop($win) } catch { }
    $ui = @{ Win = $win }
    foreach ($n in $Names) { $ui[$n] = $win.FindName($n) }
    return $ui
}

function New-Brush([string]$Hex) { (New-Object Windows.Media.BrushConverter).ConvertFromString($Hex) }

function New-Chip($Ui, [string]$Text, $Tag) {
    $b = New-Object Windows.Controls.Button
    $b.Style = $Ui.Win.Resources['Chip']
    $tb = New-Object Windows.Controls.TextBlock
    $tb.Text = $Text
    $tb.MaxWidth = 180
    $tb.TextTrimming = 'CharacterEllipsis'
    $b.Content = $tb
    $b.Tag = $Tag
    $b.ToolTip = $Text
    return $b
}

function Set-ChipSelected($Chip, [bool]$On) {
    $t = $script:Theme
    if ($On) {
        $Chip.Background = New-Brush $t.AccentSoft
        $Chip.BorderBrush = New-Brush $t.Accent
        $Chip.FontWeight = 'SemiBold'
    } else {
        $Chip.Background = New-Brush $t.ChipBg
        $Chip.BorderBrush = New-Brush $t.InputBorder
        $Chip.FontWeight = 'Normal'
    }
}

function Set-CornerPosition($Win, [double]$Lift) {
    $wa = [System.Windows.SystemParameters]::WorkArea
    $Win.Left = $wa.Right - $Win.ActualWidth
    $Win.Top  = $wa.Bottom - $Win.ActualHeight - $Lift
}

function Update-WindowPositions {
    # Focus timer sits in the bottom-right corner; the check-in card stacks above it.
    $lift = 0
    $fw = $script:FW
    if ($fw -and $fw.Win.IsVisible -and -not $fw.Moved) {
        Set-CornerPosition $fw.Win 0
        $lift = $fw.Win.ActualHeight - 24
    }
    $ci = $script:CI
    if ($ci -and $ci.Win.IsVisible -and -not $ci.Moved) { Set-CornerPosition $ci.Win $lift }
}

# ====================================================================== console mode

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
    if ($Quiet) { return }
    [void][Windows.Forms.MessageBox]::Show('Work Log Bot is already running - look for the clock icon in the tray.', 'Work Log Bot')
    return
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName WindowsFormsIntegration

if (-not ('WorkLogServer' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Text;
using System.Threading;
using System.Text.RegularExpressions;
using System.Runtime.InteropServices;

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

function Get-ForegroundInfo {
    $title = [WorkLogNative]::ForegroundTitle()
    $procId = [WorkLogNative]::ForegroundPid()
    $name = '(unknown)'
    if ($procId) { try { $name = (Get-Process -Id $procId -ErrorAction Stop).ProcessName } catch { } }
    [pscustomobject]@{ Process = $name; Title = $title }
}

function Test-FocusRunning { [bool]($script:Focus -and -not $script:Focus.Finished) }

function Update-TrayText {
    $t = if ($script:Paused) { 'Work Log (paused)' }
         elseif (Test-FocusRunning) {
             $m = [math]::Ceiling((Get-FocusRemaining) / 60)
             $label = if ($script:Focus.Mode -eq 'break') { 'Break' } else { 'Focus' }
             "$label $($script:Mid) $m min left" + $(if ($script:Focus.Task) { " $($script:Mid) " + $script:Focus.Task } else { '' })
         }
         elseif ($script:CurrentTask) { 'Now: ' + $script:CurrentTask }
         else { 'Work Log - no task yet' }
    $now = if ($script:CurrentTask) { 'Now: ' + $script:CurrentTask } else { 'No task yet' }
    $script:MiNow.Text = $now.Replace('&', '&&')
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

# ---------------------------------------------------------------------- check-in card

function Update-CheckInState {
    $ci = $script:CI
    if (-not $ci) { return }
    $t = $ci.TaskBox.Text.Trim()
    $ci.TaskHint.Visibility = if ($ci.TaskBox.Text) { 'Collapsed' } else { 'Visible' }
    $ci.AwayHint.Visibility = if ($ci.AwayBox.Text) { 'Collapsed' } else { 'Visible' }
    # The notes label follows the task in the box: "progress on" for the same task, "notes on" for a new one.
    $ci.NoteLabel.Text =
        if (-not $t) { 'Notes (optional)' }
        elseif ($t -eq $script:CurrentTask) { "Progress on '$t' since last check-in? (optional)" }
        else { "Notes on '$t' (optional)" }
    foreach ($c in $ci.Recent.Children) { Set-ChipSelected $c ($c.Tag -eq $t) }
}

function Set-CheckInExpanded([bool]$Expanded) {
    # Compact view: just the task (and the away question). Expanded: recent tasks, notes, focus timer.
    $ci = $script:CI
    if (-not $ci) { return }
    $ci.Extra.Visibility   = if ($Expanded) { 'Visible' } else { 'Collapsed' }
    $ci.KeyHint.Visibility = if ($Expanded) { 'Visible' } else { 'Collapsed' }
    $ci.TaskHint.Text      = if ($Expanded -and $ci.Recent.Children.Count) { 'Type a task, or pick a recent one below' } else { 'Type a task' }
    $ci.Win.Width          = if ($Expanded) { 440 } else { 360 }
    $ci.ExpandBtn.Content  = [string][char]$(if ($Expanded) { 0xE73F } else { 0xE740 })
    $ci.ExpandBtn.ToolTip  = if ($Expanded) { 'Show less' } else { 'Show more: recent tasks, notes and focus timer' }
}

function Complete-CheckIn([string]$Action) {
    $ci = $script:CI
    if (-not $ci -or $ci.Done) { return }
    $ci.Done = $true
    try {
        $now = Get-Date
        $awayLabel = $ci.AwayBox.Text.Trim()
        if ($ci.AwaySeconds -gt 0 -and $awayLabel) {
            Add-Activity $ci.AwayFrom $ci.AwaySeconds $awayLabel '' $awayLabel $true
        }
        if ($Action -eq 'snooze') {
            $script:LastCheckIn = $now.AddMinutes(15 - [double]$script:Cfg.CheckInEveryMinutes)
            return
        }
        $task = $ci.TaskBox.Text.Trim()
        if (-not $task) { $task = $script:CurrentTask }
        $note = $ci.NoteBox.Text.Trim() -replace '\s*\r?\n\s*', '; '
        Add-CheckInEntry $now $task $script:CurrentTask $note
        $script:CurrentTask = $task
        $script:LastCheckIn = $now
        Update-TrayText
        if ($ci.FocusMinutes -gt 0) { Start-Focus $ci.FocusMinutes }
    } catch { Write-BotLog "check-in failed: $($_.Exception.Message)" }
}

function Close-CheckIn([string]$Action) {
    $ci = $script:CI
    if (-not $ci) { return }
    Complete-CheckIn $Action
    $ci.Win.Close()
}

function Show-CheckIn {
    param([string]$Heading = 'Check-in', $AwayFrom = $null, [int]$AwaySeconds = 0)

    $open = $script:CI
    if ($open -and $open.Win.IsVisible) {
        # A card is already waiting. Replace it only if we now also need to ask about away time.
        if ($AwaySeconds -le 0 -or $open.AwaySeconds -gt 0) { return }
        $open.Done = $true
        $open.Win.Close()
    }

    $ci = New-WpfWindow (Get-CheckInXaml) @('Header', 'Title', 'Subtitle', 'ExpandBtn', 'CloseBtn', 'AwayPanel', 'AwayText', 'AwayBox', 'AwayHint',
        'TaskBox', 'TaskHint', 'Extra', 'Recent', 'NoteLabel', 'NoteBox', 'FocusRow', 'FocusChips', 'KeyHint', 'SnoozeBtn', 'SaveBtn')
    $ci.AwayFrom = $AwayFrom; $ci.AwaySeconds = $AwaySeconds
    $ci.Done = $false; $ci.Moved = $false; $ci.Focused = $false; $ci.FocusMinutes = 0
    $script:CI = $ci

    $ci.Title.Text = $Heading
    $ci.Subtitle.Text = (Get-Date).ToString('dddd d MMMM') + "  $($script:Mid)  " + (Get-Date).ToString('HH:mm')
    if ($AwaySeconds -gt 0) {
        $ci.AwayPanel.Visibility = 'Visible'
        $ci.AwayText.Text = 'Away {0}{1}{2} ({3}). What was it?' -f $AwayFrom.ToString('HH:mm'), $script:EnDash, (Get-Date).ToString('HH:mm'), (Format-Dur $AwaySeconds)
    }

    foreach ($t in @(Get-RecentTasks | Select-Object -First 6)) {
        if (-not $t) { continue }
        $chip = New-Chip $ci $t $t
        $chip.add_Click({
            $box = $script:CI.TaskBox
            $box.Text = [string]$this.Tag
            [void]$box.Focus()
            $box.CaretIndex = $box.Text.Length
        })
        [void]$ci.Recent.Children.Add($chip)
    }
    if (-not $ci.Recent.Children.Count) { $ci.Recent.Visibility = 'Collapsed' }

    if (Test-FocusRunning) { $ci.FocusRow.Visibility = 'Collapsed' }
    foreach ($m in @(0) + $script:FocusChoices) {
        $chip = New-Chip $ci $(if ($m) { "$m min" } else { 'No timer' }) $m
        $chip.add_Click({
            $script:CI.FocusMinutes = [int]$this.Tag
            foreach ($c in $script:CI.FocusChips.Children) { Set-ChipSelected $c ($c -eq $this) }
        })
        [void]$ci.FocusChips.Children.Add($chip)
        Set-ChipSelected $chip ($m -eq 0)
    }

    Set-CheckInExpanded ([bool]$script:Cfg.CheckInExpanded)
    $ci.ExpandBtn.add_Click({
        $script:Cfg.CheckInExpanded = -not [bool]$script:Cfg.CheckInExpanded
        Set-CheckInExpanded $script:Cfg.CheckInExpanded
        Save-BotConfig                                    # remember the choice for next time
    })

    $ci.TaskBox.Text = $script:CurrentTask
    $ci.TaskBox.add_TextChanged({ Update-CheckInState })
    $ci.AwayBox.add_TextChanged({ Update-CheckInState })
    Update-CheckInState

    $ci.SaveBtn.add_Click({ Close-CheckIn 'save' })
    $ci.SnoozeBtn.add_Click({ Close-CheckIn 'snooze' })
    $ci.CloseBtn.add_Click({ Close-CheckIn 'snooze' })
    $ci.Win.add_KeyDown({ if ($_.Key -eq 'Escape') { Close-CheckIn 'snooze' } })
    $ci.Header.add_MouseLeftButtonDown({ try { $script:CI.Moved = $true; $script:CI.Win.DragMove() } catch { } })
    $ci.Win.add_Activated({
        $c = $script:CI
        if ($c -and -not $c.Focused) {
            $c.Focused = $true
            $box = if ($c.AwaySeconds -gt 0) { $c.AwayBox } else { $c.TaskBox }
            [void]$box.Focus()
            $box.SelectAll()
        }
    })
    $ci.Win.add_SizeChanged({ Update-WindowPositions })
    $ci.Win.add_Closed({
        $c = $script:CI
        if ($c -and $c.Win -eq $this) {
            if (-not $c.Done) { Complete-CheckIn 'snooze' }
            $script:CI = $null
        }
    })

    $ci.Win.Show()
    Update-WindowPositions
    [System.Media.SystemSounds]::Asterisk.Play()
}

# ---------------------------------------------------------------------- focus timer

function Get-FocusRemaining {
    $f = $script:Focus
    if (-not $f) { return 0 }
    $ref = if ($f.PausedAt) { $f.PausedAt } else { Get-Date }
    return ($f.EndAt - $ref).TotalSeconds
}

function Get-FocusWidget {
    if ($script:FW) { return $script:FW }
    $fw = New-WpfWindow (Get-FocusXaml) @('Header', 'Dot', 'Mode', 'HideBtn', 'Task', 'Time', 'Track', 'Fill', 'ColDone', 'ColLeft', 'Reminder', 'ReminderText',
        'ReminderClose', 'RunButtons', 'DoneButtons', 'PauseBtn', 'PlusBtn', 'StopBtn', 'BreakBtn', 'AgainBtn', 'CloseBtn')
    $fw.Moved = $false
    $script:FW = $fw

    $fw.HideBtn.add_Click({ $script:FW.Win.Hide(); Update-WindowPositions })
    $fw.ReminderClose.add_Click({ $script:FW.Reminder.Visibility = 'Collapsed' })
    $fw.PauseBtn.add_Click({
        $f = $script:Focus
        if (-not $f) { return }
        if ($f.PausedAt) { $f.EndAt = $f.EndAt + ((Get-Date) - $f.PausedAt); $f.PausedAt = $null }
        else { $f.PausedAt = Get-Date }
        Update-FocusWidget
    })
    $fw.PlusBtn.add_Click({
        $f = $script:Focus
        if ($f) { $f.EndAt = $f.EndAt.AddMinutes(5); $f.Planned += 5; Update-FocusWidget }
    })
    $fw.StopBtn.add_Click({ Stop-Focus })
    $fw.BreakBtn.add_Click({ Start-Focus 5 'break' })
    $fw.AgainBtn.add_Click({ Start-Focus $script:LastFocusMinutes })
    $fw.CloseBtn.add_Click({ $script:Focus = $null; $script:FW.Win.Hide(); Update-TrayText; Update-WindowPositions })
    $fw.Header.add_MouseLeftButtonDown({ try { $script:FW.Moved = $true; $script:FW.Win.DragMove() } catch { } })
    $fw.Win.add_SizeChanged({ Update-WindowPositions })
    # closing (Alt+F4) only hides it, so it can be shown again
    $fw.Win.add_Closing({ $_.Cancel = $true; $this.Hide() })
    return $fw
}

function Show-FocusWidget {
    $fw = Get-FocusWidget
    if (-not $fw.Win.IsVisible) { $fw.Win.Show() }
    Update-FocusWidget
    Update-WindowPositions
}

function Set-FocusProgress($Fw, [double]$Fraction) {
    $Fraction = [math]::Max([double]0, [math]::Min([double]1, $Fraction))   # double literals: ints would round it to 0
    $Fw.ColDone.Width = New-Object System.Windows.GridLength($Fraction, 'Star')
    $Fw.ColLeft.Width = New-Object System.Windows.GridLength((1 - $Fraction), 'Star')
}

function Update-FocusWidget {
    $f = $script:Focus
    $fw = $script:FW
    if (-not $f -or -not $fw) { return }
    $isBreak = $f.Mode -eq 'break'
    $t = $script:Theme
    if ($f.Finished) {
        $fw.Mode.Text = if ($isBreak) { 'BREAK OVER' } else { 'FOCUS COMPLETE' }
        $fw.Dot.Fill = New-Brush $t.Accent
        $fw.Time.Text = if ($isBreak) { 'Back to it' } else { 'Well done' }
        $fw.Time.FontSize = 30
        $fw.Task.Text = if ($isBreak) { "$($f.Planned) min break" } else { "$($f.Planned) min" + $(if ($f.Task) { ' on ' + $f.Task } else { '' }) }
        Set-FocusProgress $fw 1
        $fw.RunButtons.Visibility = 'Collapsed'
        $fw.DoneButtons.Visibility = 'Visible'
        $fw.BreakBtn.Visibility = if ($isBreak) { 'Collapsed' } else { 'Visible' }
        $fw.AgainBtn.Content = "Focus $($script:LastFocusMinutes) min"
        $fw.ReminderText.Text = if ($isBreak) { 'Ready for the next session?' } else { 'Remember to set your Teams status back to Available.' }
        $fw.Reminder.Visibility = 'Visible'
        return
    }
    $rem = [math]::Max(0, [math]::Ceiling((Get-FocusRemaining)))
    $h = [math]::Floor($rem / 3600); $m = [math]::Floor(($rem % 3600) / 60); $s = $rem % 60
    $fw.Time.Text = if ($h -gt 0) { '{0}:{1:00}:{2:00}' -f $h, $m, $s } else { '{0:00}:{1:00}' -f $m, $s }
    $fw.Time.FontSize = 46
    $total = [math]::Max(1, $f.Planned * 60)
    Set-FocusProgress $fw (1 - $rem / $total)
    $fw.Mode.Text = if ($f.PausedAt) { 'PAUSED' } elseif ($isBreak) { 'BREAK' } else { 'FOCUS' }
    $fw.Dot.Fill = New-Brush $(if ($f.PausedAt) { $t.Text2 } else { $t.Accent })
    $fw.Task.Text = if ($isBreak) { 'Step away from the screen for a bit' } elseif ($f.Task) { $f.Task } else { 'Focus session' }
    $fw.PauseBtn.Content = if ($f.PausedAt) { 'Resume' } else { 'Pause' }
    $fw.RunButtons.Visibility = 'Visible'
    $fw.DoneButtons.Visibility = 'Collapsed'
}

function Save-FocusSession([bool]$Completed) {
    $f = $script:Focus
    if (-not $f -or $f.Mode -ne 'focus' -or $f.Saved) { return }
    $f.Saved = $true
    $elapsed = [int]([math]::Max(0, $f.Planned * 60 - [math]::Max(0, (Get-FocusRemaining))))
    if ($elapsed -ge 60) {
        try { Add-FocusEntry $f.Start $f.Planned $elapsed $f.Task $Completed } catch { Write-BotLog "focus save failed: $($_.Exception.Message)" }
    }
}

function Start-Focus([int]$Minutes, [string]$Mode = 'focus') {
    if ($Minutes -le 0) { return }
    if (Test-FocusRunning) { Save-FocusSession $false }
    $now = Get-Date
    $script:Focus = @{ Mode = $Mode; Start = $now; EndAt = $now.AddMinutes($Minutes); Planned = $Minutes
                       PausedAt = $null; Task = $script:CurrentTask; Finished = $false; Saved = $false }
    if ($Mode -eq 'focus') { $script:LastFocusMinutes = $Minutes }
    $fw = Get-FocusWidget
    if ($Mode -eq 'focus') {
        $fw.ReminderText.Text = 'Set your Teams status to Busy, and press Win+N to turn on Do not disturb.'
        $fw.Reminder.Visibility = 'Visible'
    } else {
        $fw.Reminder.Visibility = 'Collapsed'
    }
    Show-FocusWidget
    $script:FocusTimer.Start()
    Update-TrayText
}

function Stop-Focus {
    if (-not $script:Focus) { return }
    if (-not $script:Focus.Finished) { Save-FocusSession $false }
    $script:Focus = $null
    $script:FocusTimer.Stop()
    if ($script:FW) { $script:FW.Win.Hide() }
    Update-TrayText
    Update-WindowPositions
}

function Invoke-FocusTick {
    try {
        $f = $script:Focus
        if (-not $f -or $f.Finished) { $script:FocusTimer.Stop(); return }
        if (-not $f.PausedAt -and (Get-FocusRemaining) -le 0) {
            Save-FocusSession $true
            $f.Finished = $true
            $script:FocusTimer.Stop()
            Show-FocusWidget
            [System.Media.SystemSounds]::Exclamation.Play()
            Update-TrayText
            return
        }
        if ($script:FW -and $script:FW.Win.IsVisible) { Update-FocusWidget }
        if ((Get-Date).Second -eq 0) { Update-TrayText }
    } catch { Write-BotLog "focus tick failed: $($_.Exception.Message)" }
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
        } elseif (-not (Test-FocusRunning) -and ($now - $script:LastCheckIn).TotalMinutes -ge [double]$script:Cfg.CheckInEveryMinutes) {
            # scheduled check-ins wait until a focus session is over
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

$script:CurrentTask      = ''
$script:LastCheckIn      = Get-Date
$script:LastPromptDay    = ''
$script:SummaryShownDay  = ''
$script:IdleStart        = $null
$script:Paused           = $false
$script:CI               = $null
$script:FW               = $null
$script:Focus            = $null
$script:LastFocusMinutes = $script:FocusChoices[0]
$script:DashboardUrl     = $null
$script:Theme            = Get-Theme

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

$script:MiFocus = New-Object Windows.Forms.ToolStripMenuItem 'Start focus timer'
foreach ($m in $script:FocusChoices) {
    $sub = $script:MiFocus.DropDownItems.Add("$m minutes")
    $sub.Tag = $m
    $sub.add_Click({ Start-Focus ([int]$this.Tag) })
}
[void]$menu.Items.Add($script:MiFocus)
$script:MiFocusShow = $menu.Items.Add('Show focus timer'); $script:MiFocusShow.add_Click({ Show-FocusWidget })
$script:MiFocusStop = $menu.Items.Add('Stop focus timer'); $script:MiFocusStop.add_Click({ Stop-Focus })

[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Open dashboard');       $mi.add_Click({ Open-Dashboard '' })
$mi = $menu.Items.Add('Copy dashboard link');  $mi.add_Click({ if ($script:DashboardUrl) { [Windows.Forms.Clipboard]::SetText($script:DashboardUrl) } })
if ($script:DashboardUrl) { $mi.ToolTipText = $script:DashboardUrl }
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$script:MiPause = $menu.Items.Add('Pause tracking')
$script:MiPause.CheckOnClick = $true
$script:MiPause.add_Click({ $script:Paused = $script:MiPause.Checked; Update-TrayText })
$mi = $menu.Items.Add('Open data folder');     $mi.add_Click({ Start-Process explorer.exe $script:DataDir })
$mi = $menu.Items.Add('Edit settings...');     $mi.add_Click({ Start-Process notepad.exe $script:ConfigPath })
$mi = $menu.Items.Add('Reload settings');      $mi.add_Click({ Import-BotConfig; $script:Theme = Get-Theme; $script:Timer.Interval = [int]$script:Cfg.SampleEverySeconds * 1000 })
[void]$menu.Items.Add((New-Object Windows.Forms.ToolStripSeparator))
$mi = $menu.Items.Add('Exit');                 $mi.add_Click({ $script:Tray.Visible = $false; [Windows.Forms.Application]::Exit() })

$menu.add_Opening({
    $running = Test-FocusRunning
    $script:MiFocus.Text = if ($running) { 'Restart focus timer' } else { 'Start focus timer' }
    $script:MiFocusShow.Visible = [bool]$script:Focus
    $script:MiFocusStop.Visible = $running
})

$script:Tray.ContextMenuStrip = $menu
$script:Tray.add_DoubleClick({ Show-CheckIn 'Check-in' })
$script:Tray.add_BalloonTipClicked({ Open-Dashboard '' })
$script:Tray.Visible = $true
Update-TrayText

$script:Timer = New-Object Windows.Forms.Timer
$script:Timer.Interval = [int]$script:Cfg.SampleEverySeconds * 1000
$script:Timer.add_Tick({ Invoke-Tick })
$script:Timer.Start()

$script:FocusTimer = New-Object Windows.Forms.Timer
$script:FocusTimer.Interval = 1000
$script:FocusTimer.add_Tick({ Invoke-FocusTick })

# first tick shortly after start-up (shows the morning question right away)
$script:StartTimer = New-Object Windows.Forms.Timer
$script:StartTimer.Interval = 2000
$script:StartTimer.add_Tick({ $script:StartTimer.Stop(); Invoke-Tick })
$script:StartTimer.Start()

Write-BotLog "started, dashboard at $script:DashboardUrl"
[Windows.Forms.Application]::Run((New-Object Windows.Forms.ApplicationContext))

if (Test-FocusRunning) { Save-FocusSession $false }
$script:Timer.Stop()
Save-Today
[WorkLogServer]::Stop()
$script:Tray.Dispose()
$script:Mutex.ReleaseMutex()
Write-BotLog 'stopped'
