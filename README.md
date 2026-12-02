# Menu bar apps

I didn't like a few of the macOS menu bar apps I was using, so I built my own. Each one is a single Swift
file with a build script: no Xcode project, no dependencies. Feel free to take the code and build your own.

| App | What it shows |
| --- | --- |
| [AI Usage Bar](ai-usage-bar) | How much of your Claude Code or Codex plan is left and when it refills, or what your Claude, OpenAI and OpenCode API use costs, with each provider's logo. |
| [Next Meeting](next-meeting) | The next meeting from your calendars, a Join button just before a call, and a progress bar while it runs. |
| [System Stats](system-stats) | CPU, GPU, memory and disk use in two small lines. |
| [Bar Hider](bar-hider) | Hides the menu bar icons you choose behind one arrow. |

![AI Usage Bar](docs/ai-usage-bar.png) ![Next Meeting](docs/next-meeting-join.png) ![System Stats](docs/system-stats.png)

## Build one

Needs macOS 14 or later on Apple silicon and the Xcode Command Line Tools (`xcode-select --install`).

```bash
cd ai-usage-bar && ./build.sh
```

Each `build.sh` compiles the app, signs it for this Mac only, installs it in `~/Applications`, starts it and
adds a login item (`~/Library/LaunchAgents/local.<app>.plist`) that also restarts it if it crashes. Run it
again after changing `main.swift`. Each app's README says what it reads and how to remove it.

## How they stay readable

The menu bar items are drawn as template images, so macOS colours them like its own text (white on a dark
menu bar, black on a light one) and never draws them faint.

## Licence

MIT, see [LICENSE](LICENSE). The Claude, OpenAI and OpenCode logos are their owners' trademarks.
