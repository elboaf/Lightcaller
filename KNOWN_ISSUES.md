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

## 3. Blessing selection (NEW FEATURE)

Old behavior auto-cast Kings on self and Wisdom on every member missing it.
Replaced per user request with an explicit two-row selection for dual boxing:

- **Self** radio: Kings (default) / Wisdom / Sanctuary / none.
- **Party1** checkbox: Wisdom (default) / off.

Commands `/lcbless` (cycle self) and `/lcpbless` (toggle party1). Settings
persist as `BLESSING_SELF` / `BLESSING_PARTY1`. Expansion to pally-power
integration is planned separately.