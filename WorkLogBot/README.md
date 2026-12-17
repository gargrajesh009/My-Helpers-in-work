# Work Log Bot

A small Windows tray app that helps you fill in your timesheet. It asks what you're working on, records which app you're using, and shows your day on a dashboard in your browser.

It uses only what comes with Windows. Nothing to install, and your data stays on your PC.

---

## What it does

- **Asks what you're working on:** when you start your day, every 2 hours, and when you come back after being away.
- **Records your activity:** once a minute it notes which app and window is in front. Idle time is not counted.
- **Asks about time away:** if you were away 20 minutes or more (a meeting, a call), it asks what it was so that time is counted too.
- **Focus timer:** pick 25, 45, 60 or 90 minutes. A small countdown card shows the time left, and check-ins wait until you're done.
- **Dashboard:** a page at `http://localhost:8765` showing any day: time per task, a timeline, the last 7 days, apps, notes and windows. Pick a day in the calendar.

---

## Install

**You need:** Windows 10 or 11. PowerShell is already included.

1. Copy the `WorkLogBot` folder somewhere on your PC, for example `C:\Tools\WorkLogBot`.
2. Open **PowerShell** and run:

   ```powershell
   powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\install.ps1"
   ```

3. A **blue clock icon** appears in the system tray (bottom-right of the taskbar). If you can't see it, click the `^` arrow.

The bot now starts automatically about 20 seconds after you sign in to Windows. It uses a scheduled task called **Work Log Bot** (you can see it in Task Scheduler). If your PC doesn't allow scheduled tasks, the installer uses the Startup folder instead; Windows can take a few minutes after sign-in to start apps from there.

> **Tip:** to keep the icon always visible, drag it from the `^` area onto the taskbar.

### Run it once without installing

```powershell
powershell -ExecutionPolicy Bypass -WindowStyle Hidden -File "C:\Tools\WorkLogBot\WorkLogBot.ps1"
```

### Update to a new version

No need to reinstall. Replace the files in the bot folder, then restart the bot: right-click the tray icon > **Exit**, and start it again with the "Run it once" command above (or sign out and back in). Your `data` folder and settings are kept.

### Uninstall

```powershell
powershell -ExecutionPolicy Bypass -File "C:\Tools\WorkLogBot\install.ps1" -Uninstall
```

Then right-click the tray icon and choose **Exit**. Your saved data in the `data` folder is not deleted.

---

## How to use it

### The check-in card

A card appears in the bottom-right corner of your screen. It follows your Windows light or dark mode and accent colour. It **does not take keyboard focus**, so you can finish what you're typing first; click it when you're ready. You can drag it by its title.

It opens **compact**: just the task box (and the away question, if you were away). Click the **expand** button (⤢, next to ✕) for the full view with recent tasks, notes and the focus timer. Click it again (⤡) to go back. The card remembers which view you used last.

| Field | What to enter |
|---|---|
| **You were away … What was it?** | Only shown after time away. Type e.g. `Sprint planning meeting`, or leave it empty if it was a break. |
| **What are you working on?** | Your current task. |
| **Recent-task chips** *(expanded view)* | Click one to reuse a task from the last 14 days. |
| **Progress on '…' / Notes on '…'** *(expanded view)* | Optional. If you keep the same task, it asks for your progress on it. If you switch to a new task, it asks for notes on the new one. |
| **Start a focus timer?** *(expanded view)* | Optional. Pick a length to start a focus timer when you save. |

- **Save** (or press **Enter**) records your answer.
- **Snooze 15 min** (or press **Esc**, or the **✕**) asks again later.

### The focus timer

Start one from the check-in card, or right-click the tray icon > **Start focus timer** and pick a length.

- A countdown card shows the task, the time left and a progress bar, with **Pause**, **+5 min** and **Stop**.
- The **–** button hides the card; the timer keeps running. Hover the tray icon to see the time left, or choose **Show focus timer** in the tray menu.
- Scheduled check-ins wait until the timer ends. (It still asks about time away, and says good morning.)
- When the time is up, it plays a sound and offers a **5 min break** or another session.
- Sessions are saved with the day, and appear on the dashboard. A session stopped before 1 minute isn't saved.

> **Teams status:** the bot does not change your Teams status. The timer card reminds you to set it to **Busy** at the start, and back to **Available** at the end. Press **Win+N** to turn on Windows' **Do not disturb**.

> **Tip:** start task names with your project or ticket code, e.g. `PROJ-12 Billing API refactor`. The dashboard will then match your timesheet lines.

### The tray menu (right-click the icon)

| Menu item | What it does |
|---|---|
| **Check in now…** | Tell it you've switched tasks. Double-clicking the icon does the same. |
| **Start focus timer** | Start a timer: 25, 45, 60 or 90 minutes. Shows **Restart focus timer** while one is running. |
| **Show focus timer / Stop focus timer** | Shown while a timer is on. Bring back a hidden timer card, or end the session. |
| **Open dashboard** | Open the dashboard in your browser. |
| **Copy dashboard link** | Copy `http://localhost:8765/` so you can bookmark it. |
| **Pause tracking** | Stop recording, e.g. for personal browsing. The icon turns grey. Click again to resume. |
| **Open data folder** | Open the folder where your data is stored. |
| **Edit settings…** | Open the settings file in Notepad. |
| **Reload settings** | Apply changes after editing the settings. |
| **Exit** | Close the bot. |

### The dashboard

Open it from the tray menu, or go to **http://localhost:8765** in your browser. It only works while the bot is running.

- **Calendar (left):** click any day. Darker blue means more hours worked. Use `‹` `›` to change month.
- **Prev / Next**, or the **← →** keys, move one day.
- **Copy timesheet** copies each task with its hours, ready to paste.
- When you're looking at today, the page updates itself every minute.
- It opens automatically at the end of your day (18:00 by default).

What's on it:

| Section | What it shows |
|---|---|
| **Tiles** | Work time, timesheet hours (rounded to ¼ hour), day span, breaks, focus time |
| **Time by task** | Each task with its time, timesheet hours and the apps you used for it |
| **Timeline** | When you worked on what. Striped blocks are time away from the PC (meetings, calls); the thin dark strip above shows focus sessions. Hover for details. |
| **Last 7 days** | Work time per day. Click a bar to open that day. |
| **Apps** | Work time per app |
| **Check-ins, notes and focus** | What you told the bot during the day, and each focus session (completed or stopped early) |
| **Top windows** | The windows you spent the most time in |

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
| `DayEndTime` | `"18:00"` | When your day ends (24-hour time). |
| `OpenDashboardAtDayEnd` | `true` | Open the dashboard at day end. If `false`, it shows a notification instead. |
| `CheckInExpanded` | `false` | Whether the check-in card opens in the full view. The expand button changes this for you. |
| `FocusMinutes` | `[25, 45, 60, 90]` | The focus timer lengths offered, in minutes. Restart the bot after changing it. |
| `DashboardPort` | `8765` | Port for the dashboard. If it's taken, the next free one is used. Restart the bot after changing it. |
| `SampleEverySeconds` | `60` | How often it records the active window. |
| `DataFolder` | `"data"` | Where data is stored. Relative to the bot folder, or a full path. |

---

## Your data and privacy

- **Everything stays on your PC.** The dashboard is served only to this computer (`localhost`). Other computers on the network can't open it.
- Each day is one JSON file in the `data` folder, for example `data\2026-12-17.json`:

  ```json
  {"date":"2026-12-17",
  "checkins":[
    {"time":"09:00:05","task":"PROJ-12 Billing API","previousTask":"","note":"migrated 3 endpoints","noteFor":"PROJ-12 Billing API"}
  ],
  "focus":[
    {"start":"09:15:00","plannedMinutes":45,"seconds":2700,"task":"PROJ-12 Billing API","completed":true}
  ],
  "activity":[
    {"start":"09:00:00","seconds":540,"task":"PROJ-12 Billing API","app":"Code","title":"billing.ts - api - Visual Studio Code","away":false}
  ]
  }
  ```

  Minutes in a row on the same task and window are stored as one `activity` entry. `away: true` marks time away from the PC that you labelled. Each `focus` entry is one focus session; `completed` is `false` if you stopped it early.
- `bot.log` holds start, stop and error messages.
- If you used an older version, your old CSV and text files were converted to JSON once and moved to `data\old-csv`. You can delete that folder.
- **Window titles can be sensitive.** They can include email subjects, document names and web page names. Use **Pause tracking** when you need to.
- If you put the data folder inside OneDrive or a network drive, the files will be uploaded or shared with it.
- Old data is never deleted automatically. A day uses about 10–30 KB.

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
| Doesn't start after a restart | Run `install.ps1` again; it prints whether it used a scheduled task or the Startup folder. With the Startup folder, wait a few minutes after sign-in. |
| "Running scripts is disabled" | Make sure the command includes `-ExecutionPolicy Bypass`. Some company PCs block scripts completely; ask your IT team. |
| Dashboard says "Can't reach Work Log Bot" | The bot isn't running. Start it, then reload the page. |
| Dashboard link doesn't open | Check `data\bot.log` for the line `started, dashboard at …`. It shows the address in use. |
| Popups never appear | Check that **Pause tracking** isn't ticked, and check `CheckInEveryMinutes` in the settings. |
| Something seems wrong | Look in `data\bot.log` for error messages. |

## Files

| File | Purpose |
|---|---|
| `WorkLogBot.ps1` | The bot itself |
| `dashboard.html` | The dashboard page the bot serves |
| `install.ps1` | Adds or removes the bot from Windows start-up |
| `config.json` | Your settings (created on first run) |
| `data\` | Your day files (`yyyy-MM-dd.json`) and log |
