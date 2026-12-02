# AI Usage Bar

Shows how much of your AI plans is left, or what your API accounts cost, in the menu bar. It finds by itself
what is signed in on the Mac and of which kind: one provider at a time, with its logo and two small lines.

![AI Usage Bar](../docs/ai-usage-bar.png)

| Provider | Menu bar | Where the numbers come from |
| --- | --- | --- |
| Claude Code | `5h 62%  1h46m` over `W 52%  1d10h`: percent left and time until it refills | Claude's usage address, with the sign-in Claude Code keeps in the Keychain (`Claude Code-credentials`). Account and plan from `~/.claude.json`. |
| Codex | signed in with ChatGPT: its plan limits, like Claude Code. With an API key: `$12.40 month` over `$1.20 today` | `~/.codex/auth.json`. Plan limits from ChatGPT's usage address. Spending from OpenAI's costs address, which needs an OpenAI admin key (`sk-admin-…`), added from the menu. |
| Claude API | same as Codex with an API key | Anthropic's cost report. Needs an Anthropic Admin key (`sk-ant-admin…`), added from the menu. |
| OpenCode | same, or `limit 2h12m` while its free models are blocked | OpenCode's own database on the Mac (`~/.local/share/opencode/opencode.db`). |

- **Automatic** (the default) follows the app in front: switch to the Claude, Codex (ChatGPT) or OpenCode app
  and the menu bar shows that provider at once. After a terminal or code editor comes to the front, it shows
  the provider whose command-line tool wrote its files last. The menu has one line per signed-in provider;
  its submenu holds the account, the details and the actions. Providers that are not set up are under "Add".
- **Credit left:** neither Anthropic nor OpenAI lets a program read the credit left on an account, so API
  providers show the spending this month and today, in US dollars, with days counted in UTC. Set a monthly
  budget from the menu and the top line shows what is left of it (`$37.60 left`). Admin keys read the spending
  of the whole organisation.
- **Keys** added from the menu are kept in the Keychain item `AI Usage Bar`. An empty answer removes the key.
- **Updates:** Claude Code and OpenCode every 2 minutes, Codex every 5, the APIs every 10, and 5 seconds after
  the Mac wakes. After a 429 answer it waits 5 minutes.
- **Never faint:** the logo and text are always full strength. `⚠︎` after the logo means the last update
  failed or is old; the menu says why. Red means 10% or less is left.
- **Claude Code's sign-in is renewed when it expires**, the way Claude Code does it, so the numbers keep
  updating when Claude Code is not used. The app changes only the token fields, saves the item whole with
  `security add-generic-password -X` (never `security -i`, which cuts every line at 4,096 characters and so
  would save a cut-off copy), reads it back, and puts the previous text back if the saved copy differs.
  Codex's sign-in is only read.

## Be aware

- Claude's and ChatGPT's usage addresses are not public APIs, and using Claude Code's sign-in from another
  app may not be what Anthropic's terms intend. They can change or stop working at any time. Use it at your
  own risk.
- The logos are trademarks of Anthropic, OpenAI and OpenCode, shown only to name each provider. The SVG
  paths come from [Simple Icons](https://simpleicons.org) (simple-icons@13.21.0) and opencode.ai.

## Build and install

```bash
./build.sh
```

Installs `~/Applications/AI Usage Bar.app`, starts it now and at every login.

## Check from a terminal

```bash
"$HOME/Applications/AI Usage Bar.app/Contents/MacOS/AIUsageBar" --check --provider claude --png /tmp/bar.png
```

Prints every provider's lines and errors, and saves the menu bar drawing of one provider enlarged 4 times.

## Remove

```bash
launchctl bootout gui/$(id -u)/local.ai-usage-bar; rm -rf ~/Library/LaunchAgents/local.ai-usage-bar.plist "$HOME/Applications/AI Usage Bar.app"
```
