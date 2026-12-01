# Backlog

Known gaps and open questions. Deliberate omissions are listed too, with the reasoning —
a backlog that only records intentions gets the same idea proposed twice a year.

---

## Small fixes

**A stray 500×500 offscreen window belongs to the process.** Noticed while checking window
layering; harmless and never on screen, but unexplained. Suspect an artefact of forcing
SwiftUI layout before the real window exists.

---

## Open questions

**What does the usage endpoint return when a plan window is exhausted?** ClawBar
honours HTTP 429 retry instructions and retains usable readings. The exact response
from an exhausted window remains unverified. Earlier request-header measurements
are recorded in [VERIFICATION.md](VERIFICATION.md).

---

## Deliberately not done

**Per-model limits.** The popover currently shows the session and all-models totals.
The usage endpoint has returned separate model fields. Their availability across
plans and the menu bar presentation still need work.

**Claude Code installation.** Browser sign-in and basic usage work without the CLI.
Users who want to see banked reset offers can install Claude Code separately.

**Apple Silicon only — no Intel build.** `Scripts/build.sh` deliberately omits
`--arch arm64 --arch x86_64`. Universal would cost 0.4 MB and about two seconds of build
time, so the reason is not the price: there is no Intel Mac to test on, and shipping an
architecture nobody exercises means fielding bugs that cannot be reproduced. The README
badge says Apple Silicon so nobody downloads a binary that will not launch. Reversible in
one line if that changes — but it is a decision, not an oversight, and it was once
"fixed" by someone who assumed otherwise.

---

## Nice to have

**An issue template for missing usage or reset offers.** Ask for the ClawBar version,
macOS version, sign-in state and the visible error. Keep authentication tokens and
account details out of public reports.

**A styled DMG.** Currently plain `hdiutil` — a window with the app and an Applications
alias, no background art or fixed icon positions. `create-dmg` would do it, at the cost of
a Homebrew formula that anyone building from source would then also need.

**Verify the first run on a machine without Claude Code.** The Desktop-only onboarding was
checked with fixture tests. A signed installation and browser sign-in on a clean Mac
without the CLI remain to be verified.
