# Bar Hider

Hides the menu bar icons you choose and shows them again with one click, in about 100 lines.

- It adds a `‹` arrow and, to its left, a thin line. Hold ⌘ and drag any icon to the left of the line: it is
  hidden while the bar is collapsed.
- Click the arrow to show the hidden icons. They hide again after 15 seconds, or on the next click.
- Right-click the arrow for "Show icons for arranging" (no 15-second timer while you drag) and Quit.

It collapses by making the line 10,000 points wide, which pushes the icons to its left off the screen, so it
needs no permission. macOS 27 also has its own `»` button for icons that do not fit.

```bash
./build.sh
```

Installs `~/Applications/Bar Hider.app`, starts it now and at every login.
