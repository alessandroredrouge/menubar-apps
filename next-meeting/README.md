# Next Meeting

A menu bar app that shows the next meeting from the macOS Calendar app, which holds the Google calendars
added in System Settings → Internet Accounts.

- **Menu bar**, three states:
  - before a meeting: `19m · Team standup` (countdown first);
  - from 5 minutes before a call with a Meet, Zoom, Teams or Webex link until 10 minutes after it starts:
    a camera icon, `Team st.. 4m` and a `Join` button. A click joins the call; a right-click or ⌥-click
    opens the menu;
  - while a meeting runs: its title over a thin bar that fills as the meeting goes.
  With nothing left today, only the calendar icon. `✉︎2` = invitations not answered.
  `NextMeeting --preview upcoming|join|running|idle <file.png>` saves one state's drawing, enlarged.
- **Menu:** today's and tomorrow's meetings: time, title, number of people and the call (Meet, Zoom, Teams,
  Webex). Each one's submenu has the time, the organiser, the people, "Join", "Open in Calendar", and for an
  unanswered invitation "Open Google Calendar to answer". Then the invitations not answered in the next 14 days.
- **Calendars:** all of them except colleagues' calendars shared with you (a calendar named with another
  person's email inside an account named with yours). Declined, cancelled and all-day events are left out.
- **Log:** `~/Library/Logs/next-meeting.log` lists every calendar as used or skipped, the next meeting and the
  number of unanswered invitations, each time the app starts.

```bash
./build.sh
```
