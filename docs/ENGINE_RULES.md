# Rules the engine must not break, and how to change it safely

Read this before editing `rota_v8.gs` (especially `place_`, `conflict_`, `cost_`, `anneal_`, `buildModel_`). Run the tests ([TESTING.md](TESTING.md)) after every change.

## Invariants

1. **`place_` is exactly reversible.** `place_(m, s, ui, p, 1)` followed by `place_(m, s, ui, p, -1)` must leave every array and counter in the state unchanged, and the order
   in which units are placed or removed must not matter. The search places and un-places millions of times, so a counter that drifts by one corrupts every later cost silently.
   When you add anything to the state, add it to `newState_` **and** update it in `place_` in both directions.
2. **Only `place_` changes assignments.** Never write to `s.work`, `s.zero`, `s.nn`, `s.occ`, `s.assign` ... anywhere else. (`s.opt` and `s.act`, the split option in use, are changed by the moves in `anneal_`
   and `repair_`, always together, and only after the old option's units have been removed with `place_`.)
3. **Hard rules live in two places on purpose.** `u.ok` / `conflict_` stop the search ever creating a breach; `validate_` re-checks the finished rota independently. A new hard rule goes in both (and, if it depends
   only on the person and the unit, in `unitReason_` so it is decided once). If `validate_` ever reports a problem the engine did not prevent, `conflict_` and `validate_` disagree - fix that, do not silence the check.
4. **A hard rule can never be traded against the cost.** Soft things (preferences, split penalties, FY2 split, rewards for requests) go in `cost_`; anything that must never happen goes in a hard rule. Unfilled units cost `1e6`
   so the search always prefers filling a shift over any unfairness.
5. **Index conventions.** Person `p` is 0-based, day `d` is 1-based (`d = 1` is `start_date`), flat arrays are `p * W + d`, grid arrays are 0-based by day (`grid[..][d - 1]`), `occ[code * W + d]`. Shift codes are `1` weekend days, `2` nights, `3` twilights. Mixing 0- and 1-based
   days is the most likely source of an off-by-one.
6. **Shifts that are off do not exist.** If a shift type is not in `shift_types_to_include` there are no units, no output column and no summary columns for it. New code must test `cfg.on.nights` etc. rather than assume all three exist.
   `solve_` returns an empty state when there is nothing to allocate (DOC only); code after it must cope.
7. **The search uses a seeded random generator** (`makeRng_`, setting `random_seed`). Never use `Math.random` in the engine: results must be reproducible.
8. **No spreadsheet calls in the engine.** `runRota_` and everything it calls must run in plain Node. Spreadsheet reading / writing stays in `generateRota`, `writeOutputs_` and the helper scripts' outer functions.
9. **Time.** One run must finish inside the Apps Script limit (6 minutes). `cost_` is recomputed in full per move, so keep new terms cheap (loop only over the people who need it - see the FY2 term).
10. **Errors for the user are plain English** and are thrown from `buildConfig_` / `buildModel_` before anything is written. A bad sheet must abort, never produce a quietly wrong rota.
11. **Global names.** All `.gs` files share one global scope. New helper script = new prefix on every top-level name; only `rota_v8.gs` defines `onOpen`.

## Recipes

**Add a setting or weight.** Read it in `buildConfig_` (`num('name', default)`; weights are in `cfg.weights`, indexes are listed above `cost_`), use it, then add a row to the settings table in `other_variables`
(`setting_labs` / `setting_values` / note), a line in the guide sheet, and a test. Default the script to the old behaviour so a sheet without the row behaves as before.

**Add a rule that bars people from a shift for some days.** Add `rule_name` rows (day counts), put them in `BAR_RULES` with their defaults, and use them in `makeGradeGrid_`. `u.ok` already consults the grid.
Do not hard-code day numbers (28, 19, 5, 14, 3 were once hard-coded; they are now rules).

**Add a hard rule.** Decide whether it depends only on person + unit (-> `unitReason_`) or on what else is placed (-> `conflict_`), then add the same check to `validate_` with a clear message. Add a test that deliberately breaks it
(see "Negative tests" in TESTING.md).

**Add a cost term.** Add it in `cost_` (and to the `parts` result so it can be reported), give it a weight setting that defaults to 0 or to the old behaviour, and measure its effect over several seeds before making it the default
(a term that looks harmless on one seed can make the other balances worse - see the `weight_fy2_split` experiment: 5 was free, 1 and 20 were not).

**Add a shift type.** This is a large change: it touches the shift codes, `buildModel_` (units), `cost_` (`c3`), `makeOutputs_`, `validate_`, the summary and the helper scripts. Prefer a variant of an existing type (like DOC, which is a post-pass).

**Add a helper script.** New file, its own prefix, a pure `xxPlan_` function plus a thin sheet function, `module.exports` guarded by `typeof module !== 'undefined'` for the tests, a menu line in `onOpen()` of `rota_v8.gs`, a line in the guide sheet.

**Change a rest-day pattern.** Edit `block_zero_pre` / `block_zero_post` in `other_variables`, not the code. Anything new in `zeroDaysFor_` or `effZero_` must also be mirrored in `refresh_zeros.gs` (`rzPlan_`), which rebuilds the same rest days from the finished rota. The test "refresh_zeros rebuilds the engine's zero column" fails if they drift.

## Things that look wrong but are intended

- The start-up bars key on the **month the rota starts** (February = FY2s already in post). Rotas only start on the first Wednesday of February or August. Do not generalise this to other months without asking the user; per-person start dates were considered and deliberately not built.
- On a public holiday the DOC person is the twilight person even if a DOC start-up bar would cover that day. The user confirmed a public holiday cannot fall in those first days.
- The bars are measured from the first day of the rota, not from each person's own start date. People joining mid-rota are handled by the user with leave in `variable_availability`.
- `zero` and `rota_output` contain formulas (cell references), not names, when `zero_as_cell_references` is TRUE.
- After `offset_start` FY2 shifts are written as `new_FY2 1` ..., so names in `rota_output` no longer match `fixed_availability` for those cells. `dynamic_count` and `refresh_zeros` know this; a new script reading names from `rota_output` must too (`outName_`, `fy2_new_label`).
- The engine balances each FY2 row over the **whole** rota (they are one person to it). `weight_fy2_split` keeps the before / after shares in proportion to the calendar.
- A shift that nobody can take is **unfilled** (reported), not forced; the search never breaks a hard rule to fill one.
- `cost_` is a full recompute, not a delta. That is slow but simple and has no drift; do not "optimise" it into incremental updates without a very good reason and the place_ tests.
