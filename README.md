# ClawBar

![Platform](https://img.shields.io/badge/platform-macOS%2014.0%2B-brightgreen)
![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1%2B-black?logo=apple&logoColor=white)
![Notarised](https://img.shields.io/badge/Notarised-Developer%20ID-success)
[![License](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Latest release](https://img.shields.io/github/v/release/vmlrodrigues/ClawBar?label=latest)](https://github.com/vmlrodrigues/ClawBar/releases/latest)

<p align="center">
  <a href="https://github.com/vmlrodrigues/ClawBar/releases/latest/download/ClawBar.dmg"><img alt="Download ClawBar for Mac" src="https://img.shields.io/badge/Download_for_Mac-007AFF?style=for-the-badge&amp;logo=apple&amp;logoColor=white"></a>
</p>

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
            row shows two resets available and the next expiry date and time.">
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
- **Limit resets** shows how many banked resets are available and when they expire.
  Click the row for expiry details. ClawBar links to Claude’s Usage page when offer
  details are unavailable.
- How fresh the reading is, which turns amber past five minutes.

Notifications fire at **80%** and **95%** per window, once per crossing. The optional
weekly forecast alert in **Settings → Alerts** fires at most once per weekly window
after a full day of readings in that window.

## Requirements

- macOS 14 or later, on **Apple Silicon** — there is no Intel build
- A Claude **Pro** or **Max** subscription

The Claude Code CLI is optional. With it installed, ClawBar can also show limit-reset
offers, which Anthropic only returns to Claude Code.

## Install

1. [**Download ClawBar.dmg**](https://github.com/vmlrodrigues/ClawBar/releases/latest/download/ClawBar.dmg)
   and drag it to Applications.
2. Launch ClawBar and click **Sign In with Claude…**.
3. Approve the request in your browser, then return to ClawBar.

That is the whole setup. ClawBar keeps itself signed in: it renews its own access every
few hours, and Claude asks you to sign in again about once a month.

**The approval page names Claude Code, not ClawBar.** Anthropic offers no sign-in for
third-party apps, so ClawBar signs in exactly the way Claude Code does, using Claude Code's
public client ID. It asks only for read-only access to your usage and account details.
It cannot send messages, read conversations or spend your plan.

### Upgrading from 0.6.2 or earlier

The first time you open the update, click **Sign In with Claude…** and approve the request
in your browser. Your menu bar preferences, shortcuts and alert settings carry over.
ClawBar renews its own sign-in in the background and leaves Claude Code’s Keychain item
alone. You can keep Claude Code closed.

If you used a `claude setup-token` in 0.5.10 or earlier, you can delete
`com.victorrodrigues.ClawBar` / `setup-token` in Keychain Access when you no longer need
to roll back.

## How it works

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

ClawBar reads subscription usage and reset offers from an undocumented Anthropic
endpoint, `api.anthropic.com/api/oauth/usage`, using its own sign-in. It checks each usage window independently, shows when it last checked
cached offers, and respects server retry instructions. A reading can differ from Claude’s
Usage page because of timing or precision.

Usage checks are read-only. ClawBar uses local Claude Code activity to adjust its polling
interval and checks every five minutes while idle, so usage from Claude Desktop and
claude.ai can still appear in the menu bar.

To turn off the idle heartbeat:

```sh
defaults write com.victorrodrigues.ClawBar idleBehaviour off
```

This disables the idle heartbeat. ClawBar still checks when you open the popover,
while Claude Code is active or recently active, and when a reading is at least 80%.

## Privacy

- Your sign-in lives in ClawBar’s own Keychain item. ClawBar never reads Claude Code’s
  Keychain item, so macOS has no reason to ask for access to it.
- The sign-in is read-only (`user:profile`). It cannot send messages or use your plan.
- Network destinations: `api.anthropic.com` for usage, `platform.claude.com` to renew the
  sign-in, and this repository for updates. Signing in opens `claude.com` in your browser.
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
separate app identity, preferences, Keychain approval and usage history. Sparkle updates
and launch-at-login changes are disabled in Dev.
Build production explicitly with `BUILD_CHANNEL=release ./Scripts/build.sh`.

Builds for the host architecture and signs it with the first Developer ID in your Keychain.
Releases are Apple Silicon only; `--arch arm64 --arch x86_64` would make it universal if you
want that in a fork.

The version comes from the `VERSION` file and changes only when a release is cut; the
build number is the git commit count. Sparkle compares build numbers when choosing an
update, and the appcast script checks that a new release advances the feed.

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
