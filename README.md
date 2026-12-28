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
2. **Seal**: cast the selected seal if missing or wrong (detected via buff
   tooltip scan).
3. **Judgement** — only when a seal is selected (no seal ⇒ no Judgement).
4. **Blessing of Kings** on player if missing.
5. **Blessing of Wisdom** on party/raid members missing it.

## Settings (`/lcui`)

Checkboxes: enable/disable Holy Shock, Flash of Light, Holy Light; seal
choice (radio — none disables Judgement; **Seal of Wisdom** is the default);
follow on/off. Persisted in `LightcallerDB`.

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

(none yet — initial version)
