# Work Log Bot

A small Windows tray app that helps you fill in your timesheet. It asks what you're working on, records which app you're using, and shows a summary of your day at the end.

It uses only what comes with Windows. Nothing to install, and your data stays on your PC.

---

## What it does

- **Asks what you're working on:** when you start your day, every 2 hours, and when you come back after being away.
- **Records your activity:** once a minute it notes which app and window is in front. Idle time is not counted.
- **Asks about time away:** if you were away 20 minutes or more (a meeting, a call), it asks what it was so that time is counted too.
- **Shows a summary at 18:00:** time per task, your progress notes, and the apps and windows you used.

---

## Install

**You need:** Windows 10 or 11. PowerShell is already included.

1. Copy the `WorkLogBot` folder somewhere on your PC, for example `C:\Tools\WorkLogBot`.
2. Open **PowerShell** and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\install.ps1"
   ```

3. A **blue clock icon** appears in the system tray (bottom-right of the taskbar). If you can't see it, click the `^` arrow.

The bot now starts automatically every time you sign in to Windows.

> **Tip:** to keep the icon always visible, drag it from the `^` area onto the taskbar.

### Run it once without installing

```powershell
powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Tools\WorkLogBot\WorkLogBot.ps1"
```

### Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\install.ps1" -Uninstall
```

Then right-click the tray icon and choose **Exit**. Your saved data in the `data` folder is not deleted.

---

## How to use it

### The check-in popup

A small box appears in the bottom-right corner of your screen. It **does not take keyboard focus**, so you can finish what you're typing first.

| Field | What to enter |
|---|---|
| **What are you working on now?** | Your current task. The dropdown suggests tasks from the last 14 days. |
| **Progress on '…'?** | Optional. A short note on what you got done on the previous task. |
| **You were away … What was it?** | Only shown after time away. Type e.g. `Sprint planning meeting`, or leave it empty if it was a break. |

- **Save** (or press **Enter**) records your answer.
- **Snooze 15 min** (or press **Esc**) asks again later.

> **Tip:** start task names with your project or ticket code, e.g. `PROJ-12 Billing API refactor`. The summary will then match your timesheet lines.

### The tray menu (right-click the icon)

| Menu item | What it does |
|---|---|
| **Check in now…** | Tell it you've switched tasks. Double-clicking the icon does the same. |
| **Today's summary…** | Open today's summary. |
| **Yesterday's summary…** | Handy for filling your timesheet the next morning. |
| **Pause tracking** | Stop recording, e.g. for personal browsing. The icon turns grey. Click again to resume. |
| **Open data folder** | Open the folder where your data is stored. |
| **Edit settings…** | Open the settings file in Notepad. |
| **Reload settings** | Apply changes after editing the settings. |
| **Exit** | Close the bot. |

### The daily summary

It opens automatically at the end of your day. You can also open it from the tray menu.

- Use the **date picker** to see any earlier day.
- **Copy** puts the summary on your clipboard.
- **Save as .txt** saves it to the data folder. This also happens automatically at day end.

Example:

```
Work summary - Friday, 04 Dec 2026

Day span   : 09:00 - 14:29
Work time  : 5h 00m  (5.00 h)

TIME BY TASK  (use these for your timesheet)
----------------------------------------------------------------------
   2h 30m    2.50 h   PROJ-12 Billing API refactor
                      apps: chrome 0h 50m, ms-teams 0h 50m, Code 0h 50m
                      11:05  migrated 3 endpoints
   1h 30m    1.50 h   Code review
                      apps: msedge 1h 30m
   1h 00m    1.00 h   Sprint planning meeting
                      apps: (away from PC) 1h 00m
```

The second column is hours **rounded to the nearest quarter hour**, ready for your timesheet.

Tasks starting with `Break`, `Lunch`, `Personal` or `Away` are shown separately and not counted as work time.

### Summary from the command line

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\WorkLogBot.ps1" -PrintSummary today
powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\WorkLogBot.ps1" -PrintSummary yesterday
powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\WorkLogBot.ps1" -PrintSummary 2026-11-20
```

---

## Settings

Settings are in `config.json`, which is created on first run. Edit it with **Edit settings…** in the tray menu, then choose **Reload settings**.

| Setting | Default | Meaning |
|---|---|---|
| `CheckInEveryMinutes` | `120` | How often it asks what you're working on. |
| `IdleAfterMinutes` | `5` | No mouse or keyboard input for this long counts as away. |
| `AskAboutAwayAfterMinutes` | `20` | Ask "what was it?" if you were away at least this long. |
| `DayEndTime` | `"18:00"` | When to show the daily summary (24-hour time). |
| `SampleEverySeconds` | `60` | How often it records the active window. |
| `DataFolder` | `"data"` | Where data is stored. Relative to the bot folder, or a full path. |

---

## Your data and privacy

- **Everything stays on your PC.** The bot makes no internet connections.
- Data is in the `data` folder:
  - `activity-YYYY-MM-DD.csv`: one row per minute (time, task, app, window title)
  - `checkins-YYYY-MM-DD.csv`: your check-in answers
  - `summary-YYYY-MM-DD.txt`: saved daily summaries
  - `bot.log`: start, stop and error messages
- **Window titles can be sensitive.** They can include email subjects, document names and web page names. Use **Pause tracking** when you need to.
- If you put the data folder inside OneDrive or a network drive, the files will be uploaded or shared with it.
- Old data is never deleted automatically. Each day uses about 50 KB. Delete old CSV files whenever you like.
- You can open the CSV files in Excel. Close Excel before the bot writes again; if a file is open, the bot waits and saves later.

---

## Good to know

- **Calls and meetings at your PC:** if you don't touch the mouse or keyboard during a call, the bot counts you as away. When you come back it asks what it was, so you can still label it.
- **Restarting during the day:** the bot continues with your last task and doesn't ask "good morning" again.
- **Only one copy runs at a time.** Starting it again shows "already running".
- **Sleep and lock screen:** nothing is recorded while the PC is asleep or locked.

## Troubleshooting

| Problem | Fix |
|---|---|
| No tray icon | Click `^` in the taskbar. Still missing? Run the "Run it once" command above. |
| "Running scripts is disabled" | Make sure the command includes `-ExecutionPolicy Bypass`. Some company PCs block scripts completely; ask your IT team. |
| Popups never appear | Check that **Pause tracking** isn't ticked, and check `CheckInEveryMinutes` in the settings. |
| Something seems wrong | Look in `data\bot.log` for error messages. |

## Files

| File | Purpose |
|---|---|
| `WorkLogBot.ps1` | The bot itself |
| `install.ps1` | Adds or removes the bot from Windows start-up |
| `config.json` | Your settings (created on first run) |
| `data\` | Your recorded data and summaries |
