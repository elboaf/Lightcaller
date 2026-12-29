# Lightcaller

**Version:** 1.0
**Author:** Rel
**Client:** Turtle WoW 1.12 / SuperWoW

Paladin healer/buffer addon. Two-button design: one macro per mouse-wheel
direction, no window focusing needed. Built for multibox "backpack" play —
follows the main (shaman tank) and heals/buffs through two binds.

## Commands

| Command | Action |
|---------|--------|
| `/lcheal` | Healing decision — one press, one cast |
| `/lcutil` | Utility pass — follow party1, seal, judgement, buffs |
| `/lcui` | Toggle settings window |
| `/lcseal` | Cycle seal choice (none → Crusader → Righteousness → Wisdom → Light → Justice) |
| `/lcbless` | Cycle self blessing (none → Kings → Wisdom → Sanctuary) |
| `/lcpbless` | Toggle party1 Wisdom blessing |
| `/lcdebug` | Toggle debug output |
| `/lcstatus` | Healing power, known ranks, per-member pressure |
| `/lc` | Help |

## Healing rotation (`/lcheal`)

One press computes the single best action (casts are blocked outside hardware
events on 1.12, so the addon decides, the bind fires):

1. **Crisis** (top pressure ≥ 0.80): Holy Shock if off cooldown (instant, no
   mana gate), else Holy Light at crisis rank (no mana gate).
2. **Emergency Holy Shock**: anyone below `HS_THRESHOLD` (default 50%) and
   Holy Shock off cooldown → Holy Shock on the lowest-HP candidate.
3. **Low mana** (< 50%): Flash of Light (instant, Illumination returns 60% of
   base cost on crit).
4. **Normal**: Holy Light — lowest rank whose effective heal covers the
   deficit (×1.2 tank factor), mana step-down, floor at lowest known rank.
5. **Fallback**: Flash of Light if Holy Light is disabled/unavailable.

Pressure score mirrors Tidecaller: deficit × weight + live-aggro bonus +
aggro history (Banzai-1.0). Floor 0.75 below 20% HP.

## Utility pass (`/lcutil`)

First applicable action per press, in order:

1. **Follow** party1 (if `FOLLOW_ENABLED`).
2. **Seal**: cast the selected seal if missing or wrong (detected via the
   buff spell ID from SuperWoW `UnitBuff`, tooltip-scan fallback).
3. **Judgement** — only when a seal is selected (no seal ⇒ no Judgement).
4. **Self blessing** — the selected blessing (Kings / Wisdom / Sanctuary /
   none) on the player if missing.
5. **Party1 blessing** — Wisdom on party1 if selected and missing (dual-box
   starting point; pally-power integration planned later).

## Settings (`/lcui`)

Checkboxes: enable/disable Holy Shock, Flash of Light, Holy Light; seal
choice (radio — none disables Judgement; **Seal of Wisdom** is the default);
self blessing (radio: Kings — default / Wisdom / Sanctuary / none); party1
blessing (checkbox, Wisdom — default on); follow on/off. Persisted in
`LightcallerDB`.

## Known-rank detection

Same probe chain as Tidecaller: SuperWoW `IsSpellKnown` → nampower
`GetSpellIdForName` → conservative base-rank-only fallback. Cache cleared on
`LEARNED_SPELL_IN_TAB`.

## Spell data

Base heals and mana costs are **approximate vanilla values** (Tidecaller's
README documents the empirical-correction process). The rank ladder only
needs rough relative values — the lowest rank covering the deficit is
selected, and mana step-down uses nampower `IsSpellUsable`-style gating via
the known-rank cache. Correct values in-game are a later refinement.

Talents assumed (verified against octowow.st talent calculator, Dec 2025):
Healing Light 3/3 (+12% to HL/Flash/Holy Shock), Holy Shock 1/1, Divine
Favor 5/5, Holy Power 3/3, Illumination 5/5, Ironclad 2/2, Holy Judgement
3/3, Spiritual Focus 2/2, Divine Intellect 5/5, Improved Lay on Hands 2/2,
Daybreak 1/1. Blessing of Kings/Wisdom/Sanctuary buff IDs are vanilla; if
octowow re-ranks them, `BUFF_IDS` needs updating (check `/lcstatus`).

## Local Changes

### 2026-12 seal checkbox fix + blessing selection (client commit after `eb0192c`)

- **Fix: seal checkboxes never stuck.** `GetChecked()` on 1.12 returns `1` or
  `nil`, and `SetChecked(true)` does not stick; the old handler compared
  `GetChecked() == 1` against a widget that had been set with a boolean, so
  every seal click read back unchecked and only the initial "None" state ever
  rendered. Checkboxes now keep their own boolean state (`cb.checked`), set
  the widget with a literal `1`, and radio groups re-sync through
  `SetCheckbox`/`RefreshUI` (also after `/lcseal`).
- **Fix: seal detection hardened.** `RefreshSeal` now matches the buff's
  spell ID (SuperWoW `UnitBuff` 3rd return) against the seal buff IDs first;
  the tooltip prefix scan is only a fallback. (Symptom this addresses:
  "Wisdom selected but never casts" if buff detection failed.)
- **New: blessing selection.** Self-blessing radio (Kings default / Wisdom /
  Sanctuary / none) and party1 blessing checkbox (Wisdom default) replace the
  old "Kings on self + Wisdom on everyone missing it" pass. Commands:
  `/lcbless` cycles self, `/lcpbless` toggles party1. Saved as
  `BLESSING_SELF` / `BLESSING_PARTY1` in `LightcallerDB`.
- **Fix: BlessSpell nil-global error (b0376b5 regression).** The blessing
  lookup was defined after `DoBuffs` in the file; Lua 5.0 resolved the call
  as a nil global (`attempt to call global 'BlessSpell'`, line 731) and
  `/lcutil` died before reaching seal/buff steps. Moved the definition above
  `DoBuffs`. LESSON: in this codebase every shared helper must be defined
  before its first *runtime* caller — parse checks can't catch this.
- **SavedVariables note:** the old checkbox bug wrote `SEAL_ENABLED = ""`
  into `LightcallerDB` (seal silently off). After updating, re-pick the seal
  in `/lcui` or run `/lcseal`.
- **Rework: Pally Power detection model (after seal/blessings STILL failed).**
  Studied the TurtleWoW PallyPower source (ShikawaLePaladin/PallyPowerTW +
  Azgaardian/PallyPower-Turtle). Pally Power never probes spell names and
  never matches spell IDs: it scans the spellbook with
  `GetSpellName(i, BOOKTYPE_SPELL)`, tracks the highest learned rank's book
  SLOT, casts with `CastSpell(slot, BOOKTYPE_SPELL)`, and detects active
  buffs/seals by comparing `UnitBuff` TEXTURES against the spellbook icons
  (`GetSpellTexture(slot)`). Lightcaller now does the same:
  - `RebuildSpellBookIndex` indexes the spellbook by base name (text before
    the first `(`), keeping the highest rank's slot. Rescanned on
    `LEARNED_SPELL_IN_TAB` and at the start of every `/lcheal` + `/lcutil`.
  - `SpellKnown` = present in the spellbook scan (authoritative); the old
    IsSpellKnown/GetSpellIdForName probe chain is now only a fallback when
    the spellbook API is missing.
  - `CastKnownSpell` casts by spellbook slot (Pally Power's method), with
    `CastSpellByName` fallback.
  - Seal detection (`RefreshSeal`) matches buff TEXTURES against the seal
    icons from the spellbook first, static spell IDs second, tooltip scan
    last. Blessing presence (`HasBlessing`) matches the blessing's icon
    first, static IDs second. This is immune to octowow spell-ID
    renumbering and rank-suffix/tooltip text differences.
  - `/lcstatus` reports the spellbook-scan state, per-seal slot/icon
    resolution, and the seal icon-set size — use it when diagnosing.
- **Fix: blessings unreachable while follow is on (da03c4b).** `DoFollow`
  returned `true` whenever party1 existed, so `/lcutil`'s one-action-per-
  press gate always stopped there — seal worked (cast once before the buff
  existed) but DoBuffs was never reached. `DoFollow` now returns nil; the
  press falls through to seal → Judgement → blessings. KNOWN_ISSUES #6.
- **Fix: self-blessing list showed unlearned blessings (Kings default).**
  The self-blessing radio was a static Kings/Wisdom/Sanctuary list with
  Kings as the saved default — a paladin who hasn't learned Kings could
  never cast it, and selecting it did nothing. Now: default is none; the UI
  and `/lcbless` only offer blessings actually in the spellbook; a selected
  but unlearned blessing is sanitized to none on load; `/lcdebug` explains
  why a selected self blessing didn't fire; `/lcstatus` reports which
  blessings are learned. KNOWN_ISSUES #7.
- **Fix: seal checkboxes never checked (c08eaa5).** The seal checkbox
  closures captured the shared Lua 5.0 for-loop variable, so every seal
  getter compared against nil and every click wrote nil into
  `SEAL_ENABLED` — only "None" ever appeared checked, and seal casting
  silently stopped. Loop var is now captured in a local, matching the
  blessing loop. KNOWN_ISSUES #8.

### Blessings via Pally Power TW assignments (v1.1)
- **PallyPowerTW is now a hard dependency** (`## Dependencies: PallyPowerTW`
  in the TOC). Blessings are driven by Pally Power TW's per-class assignment
  table (`PallyPower_Assignments[pallyName][classID] = blessingID 0-5`,
  -1 = none; ids: 0 Wisdom, 1 Might, 2 Salvation, 3 Light, 4 Kings,
  5 Sanctuary — the same table PPBuddy reads).
- **The static blessing selection checkboxes are gone.** `/lcutil` walks the
  roster (self -> party -> raid), resolves each member's class slot in the
  assignment table, and casts the matching blessing (one cast per press).
  Buff presence is icon-texture matching against the spellbook entry, as
  before. Lightcaller also listens to `PLPWR` addon messages (SELF/ASSIGN/
  MASSIGN) and answers `REQ`, so assignments stay current without PP's UI
  being open; a rate-limited (2 s) `REQ` fires on load, on `/lcui`, and when
  a roster paladin has no cached table.
- **Greater <-> normal toggle:** `BLESSING_GREATER` (default true) picks
  which learned spell is cast for each assignment — Greater when learned,
  otherwise the normal rank automatically. Toggle in `/lcui`
  ("Greater blessings" checkbox) or `/lcgreater`.
- **`/lcbless` + `/lcpbless` replaced:** `/lcbless` and `/lcpbless` are gone;
  `/lcselfbless` cycles the paladin's OWN class slot (4) through learned
  blessings and writes straight into Pally Power TW assignments (and pushes
  a SELF line to the group). Assign other classes' blessings in Pally Power
  itself (`/pp`).
- **Migration:** on first load of v1.1 the old `BLESSING_SELF` (-> paladin
  slot) and `BLESSING_PARTY1` (-> warrior slot) values are copied into
  Pally Power TW assignments (only if those slots are empty) and the
  deprecated keys are cleared.
- `/lcui` blessing section: "Greater blessings" checkbox plus a status list
  (one line per learned blessing showing which classes it is assigned to);
  `/lcstatus` reports assignment-cache state and G/N learned flags.
