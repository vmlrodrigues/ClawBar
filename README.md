# ClawBar

![Platform](https://img.shields.io/badge/platform-macOS%2014.0%2B-brightgreen)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1%2B-black?logo=apple&logoColor=white)
![Notarised](https://img.shields.io/badge/Notarised-Developer%20ID-success)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Latest release](https://img.shields.io/github/v/release/vmlrodrigues/ClawBar?label=latest)](https://github.com/vmlrodrigues/ClawBar/releases/latest)

[![Download for Mac](https://img.shields.io/badge/Download_for_Mac-007AFF?style=for-the-badge&logo=apple&logoColor=white)](https://github.com/vmlrodrigues/ClawBar/releases/latest/download/ClawBar.dmg)

Your Claude subscription usage in the menu bar — the **5-hour session window** and the
**weekly limit**, with reset countdowns, a projection of where the week is heading, and
warnings before you run out.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/menubar-dark.png">
  <img src="docs/menubar-light.png" width="440"
       alt="ClawBar's menu bar item in each mode: a clock glyph with 7% · 28m for the session
            window, a calendar glyph with 20% · 6d 4h for the weekly one, both together, and
            the same session item in orange at 82% and red at 96%.">
</picture>

ClawBar lives in the menu bar. The download is Developer ID signed and notarised by Apple.

---

## What it shows

**In the menu bar**, the clock identifies the session and the calendar identifies the
week. Choose **Session**, **Weekly**, or **Both** in **Settings → Menu Bar**.
Single-window modes can show a countdown. **Both** shows the two percentages.
[See Menu Bar Settings](docs/menu-bar-settings.png).

**Two global shortcuts**, both set in Settings and both working from any app, with no
Accessibility permission needed:

| | |
|---|---|
| **Open the popover** | Same as clicking the menu bar item. Ships unbound — pick your own. |
| **Cycle session → weekly → both** | ⌃⌥⌘U out of the box. |

Neither combination is claimed for you beyond that one legacy default: a global shortcut is
system-wide, and guessing what is free on someone else's machine is not a guess worth making.

The figure turns **orange at 80%** and **red at 95%**. Nothing below that, deliberately:
a colour that fires when nothing needs doing is a colour you stop reading.

**Click it** for both windows in full:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/windows-dark.png">
  <img src="docs/windows-light.png" width="460"
       alt="ClawBar popover with sample readings. The current session shows 22% used.
            All models shows 14% used and a weekly projection of 89%. The Limit resets
            link and the footer controls appear below the meters.">
</picture>

- Percentage used, a progress bar, and when the window resets — named by day, so
  `resets Thu 5:00 am · in 4d 8h` rather than an ambiguous bare time. Times and dates use
  your own conventions: the 12- or 24-hour clock as your system is set, and the field order
  your locale puts them in.
- **Usage projections** show the estimated end-of-window percentage on the meter.
  The session projection appears once it reaches 60%. Chevrons mark overflow past 100%.
- After a weekly reset, **Based on recent history** identifies an estimate that uses
  the previous week's observed pace. It switches to the current week's pace after
  a day of readings. **Settings → Menu Bar → Show weekly forecast range** adds
  low and high estimates to the popover. In that view, chevrons mark overflow at the
  high end of the range.
- If only one usage window is available, the menu bar shows that reading and the
  popover labels the missing window.
- **Usage credits**, if you have them and have used any.
- **Limit resets** opens Claude's Usage page to check offers and expiry dates. The setup
  token supplies usage windows and their reset times. Banked offers are tracked separately
  by Claude. The Usage page is also available under **Settings → General**.
- How fresh the reading is, which turns amber past five minutes.

Notifications fire at **80%** and **95%** per window, once per crossing. The optional
weekly forecast alert in **Settings → Alerts** fires at most once per weekly window
after a full day of readings in that window.

## Requirements

- macOS 14 or later, on **Apple Silicon** — there is no Intel build
- A Claude **Pro** or **Max** subscription
- **Claude Code**, once, to mint a token

That last one catches people out. Claude Desktop does not include the Claude Code CLI, so
if you only use Claude for chat and Cowork you will still need to install it — but only to
run one command. You never have to use it again, and a token lasts about a year. ClawBar
detects whether it is present and tells you.

## Install

1. [**Download ClawBar.dmg**](https://github.com/vmlrodrigues/ClawBar/releases/latest/download/ClawBar.dmg)
   and drag it to Applications.
2. Launch it. It will ask for a token.
3. In a terminal:
   ```sh
   claude setup-token
   ```
4. Paste the result into the window.

The token is stored in your login Keychain and sent only to `api.anthropic.com`. ClawBar
updates itself from here on, via Sparkle.

## How it works, and what that costs you

There is no public API for subscription usage.

That surprises people, because Anthropic *does* publish a usage API. The Admin endpoints
`/v1/organizations/usage_report/messages` and `/v1/organizations/cost_report` report API usage and cost
broken down by model, workspace and service tier — genuinely detailed, genuinely
documented. Two separate things stop it helping here.

**It needs an Admin key** (`sk-ant-admin…`), issued by an admin of a Console organisation.
An individual subscription alone does not grant Admin API access. Eligible plans can now
link a Console organisation for [monthly API credits](https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans),
but that does not turn API accounting into a subscription allowance endpoint.

**And it measures a different ledger.** Those endpoints report *API platform spend* —
tokens billed against a pay-as-you-go account. Your Pro or Max plan is a *subscription
entitlement*: a 5-hour session window and a weekly cap, which are not billed per token and
do not appear in that accounting at all. The two get conflated constantly, but they are
separate systems. Even an enterprise customer with unrestricted Admin access could not
build ClawBar from those endpoints — they would learn how many tokens their API keys
burned, not how much of their plan was left.

That distinction is also why ClawBar cannot show everything Claude's own Usage panel does.
The panel can have per-model weekly meters; those were not present in the response
headers observed by ClawBar. The Admin API's per-model token accounting measures a different thing.

So ClawBar makes one minimal request to `/v1/messages` and reads the
`anthropic-ratelimit-unified-*` **response headers**. The reply is discarded; the headers
are the payload.

Three consequences worth understanding before you rely on it.

**These headers are undocumented.** They are not in Anthropic's published response-header
table. They can change shape or vanish without notice. ClawBar validates each window
independently, retains the last valid reading on failure, and marks missing data as
unavailable. Retries back off and respect server retry instructions.
[VERIFICATION.md](VERIFICATION.md) records exactly what was observed and how, so a future
failure can be diagnosed rather than guessed at.

**The figure can differ from Claude's Usage panel.** Observed fractions have whole-percentage
precision: `0.47` displays as 47%. Differences may reflect reading times or server-side
precision. We have not verified how Anthropic rounds internally, and cannot guarantee
that ClawBar is always lower. ClawBar rounds the supplied fraction to the nearest whole
percentage to avoid floating-point truncation errors; it does not add a speculative point.

**Checking costs a request.** A tiny one — 8 input and 1 output token on Haiku, which did
not move reported utilisation across 110 logged samples — but a real inference call, and it
appears to anchor a 5-hour session window. So ClawBar checks on evidence that you are
*already* using Claude Code, watching `~/.claude`, rather than on a fixed timer. Once you
stop, it falls back to a five-minute heartbeat — because usage from claude.ai and the desktop
app is invisible to it, and a frozen number is worse than a slightly early window.

To turn off the idle heartbeat:

```sh
defaults write com.victorrodrigues.ClawBar idleBehaviour off
```

This disables the idle heartbeat. ClawBar still checks when you open the popover,
while Claude Code is active or recently active, and when a reading is at least 80%.

## Privacy

- Your token lives in the login Keychain. Never on disk in plain text, never in logs.
- The only network destinations are `api.anthropic.com` and this repository, for updates.
  No telemetry, no analytics.
- The optional usage log at `~/Library/Application Support/ClawBar/usage-log.jsonl`
  records utilisation percentages and reset timestamps. No token, no prompts, no
  conversation content. Turn it off in Settings.

## Building from source

```sh
swift package resolve
./Scripts/build.sh            # signed ClawBar Dev preview; SIGN=0 for ad-hoc signing
```

Local builds produce `dist/ClawBar Dev.app`, with a spanner in the menu bar and a
separate app identity, preferences, Keychain entry and usage history. On first launch,
the development app copies an existing ClawBar token into its own Keychain entry;
replacing or removing that copy does not change the release token. Sparkle updates and
launch-at-login changes are disabled. The installed release is not replaced.
Build production explicitly with `BUILD_CHANNEL=release ./Scripts/build.sh`.

ClawBar Dev has an opt-in **Show Claude Code reset offers** setting under **General**.
The prototype reads the signed-in Claude Code account's Keychain item when you check
for offers. Usage meters still use the setup token. Release builds link to Claude Usage.

Builds for the host architecture and signs it with the first Developer ID in your Keychain.
Releases are Apple Silicon only; `--arch arm64 --arch x86_64` would make it universal if you
want that in a fork.

The version comes from the `VERSION` file and changes only when a release is cut; the
build number is the git commit count, derived automatically. Sparkle compares the build
number, so it must always increase — deriving it removes any chance of a duplicate, which
would silently break updates for anyone already on that build.

A release needs a clean, pushed source commit and an App Store Connect API key. Copy
`.env.example` to `.env` and follow [the release workflow](DESIGN.md#11-sparkle),
then build the release bundle explicitly:

```sh
BUILD_CHANNEL=release ./Scripts/build.sh
./Scripts/notarize.sh         # notarise app + DMG, staple both
./Scripts/appcast.sh          # sign for Sparkle, update appcast.xml
```

The icon is generated rather than drawn:

```sh
swift Scripts/make-icon.swift
iconutil -c icns dist/AppIcon.iconset -o Resources/AppIcon.icns
```

## Design notes

[DESIGN.md](DESIGN.md) covers the architecture and the reasoning behind the choices that
are not obvious — why checking is gated on filesystem activity, why the status item is
AppKit while everything else is SwiftUI, why the projection uses the rate since the last
reset rather than a recent one, and why the menu bar never labels a window with a
duration-shaped string.

[BACKLOG.md](BACKLOG.md) lists the known gaps, and the things deliberately not done with
the reasoning for each.

## Not affiliated with Anthropic

ClawBar is an independent, unofficial tool. It is not made, endorsed, or supported by
Anthropic. "Claude" and "Anthropic" are trademarks of Anthropic PBC, used here only to
describe what the app does. It relies on undocumented behaviour and may stop working at
any time — use it accordingly.

## Licence

MIT — see [LICENSE](LICENSE). Sparkle is used under the MIT licence, © Sparkle Project
contributors.
