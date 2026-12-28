# Lightcaller — Known Issues

## 1. Seal checkboxes unselectable; only "None" selectable (FIXED)

**Symptom:** In `/lcui`, clicking a seal checkbox never enabled it; the box
stayed unchecked. Only "None" appeared selected. Seal of Wisdom was the
default setting but the paladin never cast it.

**Root cause:** On 1.12, `CheckButton:GetChecked()` returns `1` or `nil`
(flag style), and `SetChecked()` only sticks with a numeric value — passing
boolean `true` does not check the button. `MakeCheckbox` initialized with
`SetChecked(true)` (no visual check) and its handler read
`cb:GetChecked() == 1`, which evaluated false for the seal rows; the radio
`SetSeal` then re-rendered all boxes unchecked. "None" worked because its
initial state was unchecked, matching the setting.

**Fix:** Checkboxes now keep their own boolean state (`cb.checked`), set the
widget with a literal `1`/`nil`, and toggle from the stored state rather than
re-reading the widget. Radio groups (`SetSeal`, `SetSelfBless`) and a new
`RefreshUI()` re-sync every box when the setting changes from elsewhere
(e.g. `/lcseal`). Commit: see git log after `eb0192c`.

## 2. "Wisdom selected but never casts" — candidate: buff detection (HARDENED, verify in-game)

**Symptom:** With Seal of Wisdom selected, `/lcutil` never cast it.

**Root cause (suspected, not confirmed in-game):** `RefreshSeal()` detected
the active seal by tooltip prefix scan; if the seal buff tooltip text on this
client does not begin with the seal name (rank suffix, localized/custom
text), detection always returned "no seal" — harmless for casting, but it
would also mean wrong-seal replacement never fires. The old code could not
explain a total failure to cast, which points at issue #1 (the user could
never confirm which seal was actually selected in the UI) or the known-rank
probe.

**Fix:** `RefreshSeal()` now matches the buff spell ID (SuperWoW `UnitBuff`
3rd return) against `SEAL_BUFF_IDS` first; tooltip scan is the fallback.
If seals still don't cast after issue #1's fix, run `/lcstatus` and check:
the probe method line, `Seal: ...` selection, and `Active seal buff:` after
manually casting one.

**Follow-up (2026-12, after first fix):** seals STILL didn't cast and
`/lcutil` threw `attempt to call global 'BlessSpell' (a nil value)` at line
731. Two stacked causes: (a) the saved DB contained `SEAL_ENABLED = ""` —
written by the old broken checkbox handler — so the seal was silently off
even with the UI fixed; (b) `BlessSpell` was defined below `DoBuffs` and
resolved as a nil global, killing the util pass before seal/buff steps.
Fix: lookup moved above `DoBuffs`; user re-picks the seal in `/lcui`.

## 4. BlessSpell nil-global error (FIXED — b0376b5 regression)

**Symptom:** `/lcutil` errored `Lightcaller.lua:731: attempt to call global
'BlessSpell' (a nil value)`; seals and blessings never fired.

**Root cause:** `BlessSpell`/`BLESSING_NAMES` were defined in the
slash-command section, below `DoBuffs`' definition. Lua 5.0 binds the call
site to a GLOBAL (nil) because no local was in scope at compile time.

**Fix:** definition moved above `DoBuffs`. `/lcstatus` now prints a
`Blessing lookup: Kings=ok ...` sanity line. House rule reaffirmed: shared
helpers must precede their first runtime caller; lupa parse checks cannot
catch forward references.

## 6. Blessings never cast while seal works (FIXED — da03c4b)

**Symptom:** After the Pally Power rework, the seal casts but blessings
never do, regardless of selection.

**Root cause:** `DoFollow()` returned `true` whenever party1 existed, and
`UtilPass` fires only the FIRST applicable action per press — so with
follow enabled and party1 present, every press stopped at DoFollow. The
seal "worked" because it was cast once early (before the buff existed, the
pass reached DoSeal on that press); after the seal buff appeared, DoSeal
returned false and the press died at DoFollow before ever reaching
DoBuffs. Blessings were unreachable, not broken.

**Fix:** `DoFollow` now returns nil — the follow intent is satisfied by the
`FollowUnit` call itself (sibling precedent: Tidecaller/Mooncaller call it
unconditionally). The press falls through to seal → Judgement → blessings.
Also added debug lines (visible with `/lcdebug`) explaining why a selected
party1 blessing did not fire (party1 missing / not in spellbook / already
present).

**Note:** `BLESSING_PARTY1` is currently saved as `""` (off) in
SavedVariables and `BLESSING_SELF` is absent (defaults to Kings) — re-check
the party1 box in `/lcui` if you want Wisdom on party1.

## 5. Seals/blessings still not firing after fixes 1-4 (REWORKED — Pally Power model, 157b2f7)

**Symptom:** Even after the checkbox fix and the BlessSpell fix, seals and
blessings still did not get cast in game.

**Root cause (analysis):** Lightcaller's known-spell detection relied on
name probes (`IsSpellKnown` / nampower `GetSpellIdForName`) with guessed
rank-suffix formats, and buff detection relied on tooltip text / static
spell IDs. On this client (octowow custom content) both can silently fail:
a probe miss makes `SpellKnown` return false, so `DoSeal`/`DoBuffs` bail
out without casting; wrong buff IDs make presence checks always/never true.
The TurtleWoW PallyPower addons (studied: ShikawaLePaladin/PallyPowerTW,
Azgaardian/PallyPower-Turtle) avoid all of this: spellbook scan for
learning, spellbook SLOT casts, and buff detection by icon texture.

**Fix:** adopted the Pally Power model wholesale —
- `RebuildSpellBookIndex`: `GetSpellName(i, BOOKTYPE_SPELL)` scan, base
  name = text before first `(`, highest learned rank's slot kept.
- `SpellKnown`: spellbook scan authoritative; probe chain only as fallback.
- `CastKnownSpell`: `CastSpell(slot, BOOKTYPE_SPELL)` (Pally Power's cast
  path), `CastSpellByName` fallback.
- `RefreshSeal`: buff TEXTURE vs spellbook-icon match first (Pally Power's
  seal detection), static IDs second, tooltip scan last.
- `HasBlessing`: icon match first, static IDs second.
- Spellbook rescanned on `LEARNED_SPELL_IN_TAB` and at the top of every
  `/lcheal` and `/lcutil` press.
- `/lcstatus` diagnostics: spellbook-scan state, per-seal slot/icon, icon-
  set size.

**Verification:** in game — `/lcstatus` should show `Spellbook scan:
active`, seal slots/icons resolved, and after `/lcutil` the `Active seal
buff:` line should show the selected seal.

## 3. Blessing selection (NEW FEATURE)

Old behavior auto-cast Kings on self and Wisdom on every member missing it.
Replaced per user request with an explicit two-row selection for dual boxing:

- **Self** radio: Kings (default) / Wisdom / Sanctuary / none.
- **Party1** checkbox: Wisdom (default) / off.

Commands `/lcbless` (cycle self) and `/lcpbless` (toggle party1). Settings
persist as `BLESSING_SELF` / `BLESSING_PARTY1`. Expansion to pally-power
integration is planned separately.
## 7. Self blessing never casts; Kings listed though not learned (FIXED)

**Symptom:** Party1 blessing works, but the self blessing never casts.
Kings appears in the `/lcui` list even though the paladin has not learned
it; Kings was the default selection.

**Root cause:** The self-blessing radio was a static Kings/Wisdom/Sanctuary
list and `BLESSING_SELF` defaulted to "Kings". `DoBuffs` checks
`SpellKnown(selfSpell)` before casting, so with Kings unlearned the check
fails silently and nothing is cast — selecting Kings looked like a dead
checkbox. (Party1 worked because Wisdom IS learned.)

**Fix:**
- `BLESSING_SELF` default changed to "" (none).
- The `/lcui` self-blessing list and `/lcbless` cycle now only offer
  blessings actually present in the spellbook (spellbook scan is the
  authority, per the Pally Power model).
- A saved selection that is not learned is ignored at cast time and
  reported via `/lcdebug` ("Self blessing: ... not in spellbook").
- `/lcstatus` now prints `Blessings: Kings=not-learned Wisdom=known ...`
  and the current self-blessing selection.

**Why Kings was on the list at all:** it was a hardcoded vanilla option
list from the initial blessing-selection feature, not derived from the
character's spellbook. It is now derived.

## 8. Seal checkboxes in /lcui never check; selecting one clears SEAL_ENABLED (FIXED)

**Symptom:** In `/lcui`, clicking any seal checkbox leaves it unchecked.
Only the "None" checkbox appears to work. Default setting (Wisdom) is
shown correctly on open, but any click destroys the selection.

**Root cause:** Lua 5.0 shared-loop-variable trap (same one documented in
the blessing loop). The seal checkbox loop created getter/setter closures
capturing the shared `seal` for-loop variable. After the loop ends the
variable is nil, so every seal closure compared `SEAL_ENABLED == nil`
(never true for a real seal name) and called `SetSeal(nil)` — the saved
setting was overwritten with nil on every click. `RefreshUI` then matched
`entry.name == ""` for all boxes; "None" was the only box whose getter
doesn't use the loop variable (`not SEAL_ENABLED`), so it was the only one
that could ever appear checked. Side effect beyond the UI: with
`SEAL_ENABLED` nil, seal casting via /lcutil silently stopped too.

**Fix:** capture the loop variable in a local (`local sName = seal`)
before building the closures — commit c08eaa5, same pattern the blessing
loop already used.

**Verification:** in game — clicking each seal checkbox checks it and
unchecks the others; `/lcstatus` shows the selected seal; `/lcutil` casts
the selected seal.
