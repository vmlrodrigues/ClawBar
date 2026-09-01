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

No dock icon. Around 15 MB and 0% CPU between checks. Signed with a Developer ID and
notarised by Apple, so Gatekeeper stays quiet.

---

## What it shows

**In the menu bar**, always visible: a glyph for which window you are looking at — a clock
for the session, a calendar for the week — the percentage used, and how long until it
resets.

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
       alt="The popover's two rows. Current session at 7%, resetting in 28 minutes. All
            models at 45%, with a paler orange extension of the bar reaching 90% and a
            caret labelled 'projected 90%' beneath it, resetting in 4 days 16 hours.">
</picture>

- Percentage used, a progress bar, and when the window resets — named by day, so
  `resets Thu 5:00 am · in 4d 8h` rather than an ambiguous bare time. Times and dates use
  your own conventions: the 12- or 24-hour clock as your system is set, and the field order
  your locale puts them in.
- **A projection for the week.** A translucent extension of the bar shows where you are
  heading, with the figure on a caret beneath it. If you are heading past 100%, chevrons
  appear beyond the bar's right edge — `›`, `››`, `›››` — because a clamped bar cannot
  tell you whether you will scrape past the limit or blow through it twice over.
- **Usage credits**, if you have them and have used any.
- How fresh the reading is, which turns amber past five minutes.

Notifications fire at **80%** and **95%** per window, once per crossing.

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
`/v1/organizations/usage_report/messages` and `/cost_report` report token consumption
broken down by model, workspace and service tier — genuinely detailed, genuinely
documented. Two separate things stop it helping here.

**It needs an Admin key** (`sk-ant-admin…`), issued by an admin of a Console organisation.
Individual Pro and Max accounts have no such organisation, so there is nobody to issue one
and nothing to issue it against. The same applies to Claude Code Analytics and Enterprise
Analytics.

**And it measures a different ledger.** Those endpoints report *API platform spend* —
tokens billed against a pay-as-you-go account. Your Pro or Max plan is a *subscription
entitlement*: a 5-hour session window and a weekly cap, which are not billed per token and
do not appear in that accounting at all. The two get conflated constantly, but they are
separate systems. Even an enterprise customer with unrestricted Admin access could not
build ClawBar from those endpoints — they would learn how many tokens their API keys
burned, not how much of their plan was left. On a subscription-only account the honest
answer is zero, because nothing is being spent on the platform.

That distinction is also why ClawBar cannot show everything Claude's own Usage panel does.
The panel has a per-model weekly meter; no rate-limit header carries it, and the Admin API
cannot reach it either, because it lives on the subscription side too.

So ClawBar makes one minimal request to `/v1/messages` and reads the
`anthropic-ratelimit-unified-*` **response headers**. The reply is discarded; the headers
are the payload.

Three consequences worth understanding before you rely on it.

**These headers are undocumented.** They are not in Anthropic's published response-header
table. They can change shape or vanish without notice, and if they do, ClawBar breaks.
[VERIFICATION.md](VERIFICATION.md) records exactly what was observed and how, so a future
failure can be diagnosed rather than guessed at.

**The figure can read one point below Claude's own Usage panel.** The header carries two
decimal places of a 0–1 fraction — whole percentage points — and floors. So `0.47` means the
truth is anywhere in 47.00–47.99%, while Claude's panel holds the real number and rounds it:
47.6 shows there as 48%, and here as 47%.

Both are honest about what they know. The precision is simply not in the header, and rounding
up to chase the official figure would invent a digit that was never sent. It resolves itself
as usage climbs. A consequence worth knowing: ClawBar can read low but never high, so the
number is a floor on your usage, not a ceiling.

**Checking costs a request.** A tiny one — 8 input and 1 output token on Haiku, which did
not move reported utilisation across 110 logged samples — but a real inference call, and it
appears to anchor a 5-hour session window. So ClawBar checks on evidence that you are
*already* using Claude Code, watching `~/.claude`, rather than on a fixed timer. Once you
stop, it falls back to a five-minute heartbeat — because usage from claude.ai and the desktop
app is invisible to it, and a frozen number is worse than a slightly early window.

If you would rather it never started a session window on your behalf, turn the heartbeat off:

```sh
defaults write com.victorrodrigues.ClawBar idleBehaviour off
```

The display then only refreshes when you open the popover. It is a `defaults` key rather than
a checkbox because deciding it needs the two paragraphs above, and most people should not
have to read them.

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
./Scripts/build.sh            # SIGN=0 to skip code signing
```

Builds for the host architecture and signs it with the first Developer ID in your Keychain.
Releases are Apple Silicon only; `--arch arm64 --arch x86_64` would make it universal if you
want that in a fork.

The version comes from the `VERSION` file and changes only when a release is cut; the
build number is the git commit count, derived automatically. Sparkle compares the build
number, so it must always increase — deriving it removes any chance of a duplicate, which
would silently break updates for anyone already on that build.

Releasing additionally needs an App Store Connect API key — copy `.env.example` to `.env`
— then:

```sh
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
