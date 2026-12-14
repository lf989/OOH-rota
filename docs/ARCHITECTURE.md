# Architecture

Everything below describes `rota_v8.gs` unless another file is named. Function names are the ones in the code; search for them.

## 1. The pipeline

`generateRota()` (menu) reads the sheets into 2-D arrays and calls `runRota_(inputs, opts)`, which has **no spreadsheet calls**:

```
other_variables ──► buildConfig_ ──► cfg
fixed / variable / requests + cfg ──► buildModel_ ──► m   (static: staff, units, blocks, eligibility, grid)
m ──► solve_ ──► s                                       (state: who holds which unit)
          construct_  greedy first draft (requests first, most constrained shifts first)
          repair_     fill any empty unit by bumping and re-homing (tryInsert_)
          anneal_     simulated annealing against cost_ ; moves applied with place_
m, s ──► docPass_ ──► DOC allocation (after everything else)
m, s ──► makeOutputs_ ──► rota rows + fairness summary rows
m, s ──► validate_, requestReport_, preferenceReport_, conflictReport_, holidayCover_   (independent checks / reports)
```

`runRota_` returns `{ model, state, out, problems, warnings, cost, holidays, requests, preferences, conflicts, doc }`; `writeOutputs_` then writes the sheets (columns beyond the
shift columns are cleared, and holiday rows coloured).

## 2. Configuration (`buildConfig_`)

`other_variables` holds several independent tables side by side. They are read by **heading name** (a trailing `(LIVE)` or `(reference only)` is ignored, so headings can be tagged):

- Block 1: `date_range_labs` / `date_range` (`start_date`, `end_date`, `offset_start`), `public_holidays`, `nested`, `shift_types_to_include`, `grade_order`, `setting_labs` / `setting_values` (weights and search settings).
- `shift_*` table: one row per shift type - hours, tolerance, `shift_spaces_against` (the CIs), `take_the_mean`, output column name, day-flag suffix.
- `block_*` table: one row per block kind - split options, zero (rest-day) pre/post pattern, the `fixed_availability` column holding the max-in-a-row limit.
- `rule_*` table: `rule_name` / `rule_value` for start-up rules (`start_up_nights`, `induction`, the `fy2_bar_*`, `new_starter_bar_*`, `gp_bar_doc` day counts, `fy2_new_label`).

A filled cell overrides the older list columns (`tolerance`, `shift_CIs`, `zero_pattern_*`, `split_*`); a blank cell keeps the default. Invalid input stops the run with an `Error`.
`cfg.on = { nights, weekends, twilights }` comes from `shift_types_to_include`: a shift that is not listed gets no units, no output column and no summary columns. `cfg.docOn` and `cfg.zeroOn` switch the DOC and zero columns.

## 3. The model (`buildModel_`)

Everything that does not change while searching:

- **Staff** (`m.staff[p]`): grade, flags, limits, WTE. Order is the order of `fixed_availability`. `m.fy2No[p]` numbers the FY2 rows (1, 2 ...).
- **Calendar**: `m.N` days, `m.dow[d]` (1 = Mon .. 7 = Sun), `m.hol[d]` public holidays, `m.sister[d]` nested sister-rota nights.
- **Availability**: `m.leave[p*W+d]` (hard), `m.pref[p*W+d]` (0..1 prefer-off), requests in `m.reqFeas` (those that pass the static rules).
- **Units and blocks**: the calendar is cut into blocks (Mon-Thu nights, Fri-Sun nights, Sat-Sun weekend days, single twilights). Each block gets one unit list per split option
  (`2+2`, `3+1` ...). `u.zero` is the rest days that unit needs; `u.joinNext` / `u.joinPrev` link a Thursday piece with the Friday piece after it for joined runs.
- **Static eligibility** (`unitReason_` -> `u.ok`, `u.elig`): everything that depends only on the person and the unit - on that rota at all, grid bar, leave on the unit's days or rest days,
  twilight day flags, `nights_start`, allowed days of the week, max in a row. The induction rule then trims the first N night blocks to the most senior eligible people.
- **The grid** (`makeGradeGrid_`): `grid[shift][group][day-1]` for shifts nights / weekends / twilights / DOC and groups `FY2`, `other_new`, `gp`, `old_hand`. All the day counts are `rule_*` rows. See "Start-up rules" below.

### Start-up rules (the grid)

Rotas start on the first Wednesday of February or August, and the code uses the start month to decide who is new at the start (`startBar = startMonth !== 2` in `makeGradeGrid_`):

| Rota | At the start | From `offset_start` |
|---|---|---|
| February (to August) | FY2s are the December starters, already in post: **no** start-up bar for them on nights, weekends, twilights or DOC | the April starters arrive: FY2 bars apply (`fy2_bar_nights` 28, `fy2_bar_weekends` 19, `fy2_bar_twilights` 5, `fy2_bar_doc` 3 days) |
| August (to February) | FY2s are the new August starters: all four FY2 bars apply from day 1 | the December starters arrive: the FY2 bars apply again |

Other groups, in every rota: `new_starter` TRUE people are barred for `new_starter_bar_*` days from day 1 (nights 14, weekends 0, twilights 0, DOC 3); GPST1 and GPST2 are barred from DOC for `gp_bar_doc` days (3) from day 1, new starter or not. FY2 takes precedence over `new_starter` for an FY2 row.
Limits of the rule: it is per rota, not per person (there is no start date per person; a mid-rota joiner is given leave in `variable_availability`), and on a public holiday DOC goes to the twilight person without the DOC bar (a holiday cannot fall in those first days).
Origin: this is the `grade_grid` of the R script v2, which assumed the August case and overrode it `if(date_range$start_month==2)`. The port made the day counts rules, fixed a bug where a missing `offset_start` doubled the FY2 bars, added the GPST DOC bar, and made the FY2 DOC bar follow the February override (in v2 December starters were barred from DOC for the first 3 days of a February rota).

## 4. The state (`newState_`) and `place_`

The state is a set of flat typed arrays, documented above `newState_`. `place_(m, s, ui, p, +1/-1)` is the only function that changes assignments, and it keeps every counter in step
(work, occ, rest days, totals, weekend counts, holiday counts, running preference total). Rest days come from `effZero_`, which depends on the neighbouring unit when nights are joined.
`conflict_(m, s, ui, p)` answers "can p take unit ui given what is already placed" using the dynamic hard rules (already working, on a rest day, tolerances to other shifts, max in a row, joined-run length).

## 5. The cost (`cost_`)

A single number the search minimises, in priority order (weights are the `weight_*` settings):

1. hours per WTE spread (`weight_hours`), then weekends worked per WTE (`weight_weekends`), then each shift type per WTE (`weight_shift_types`);
2. `1e6` per unfilled unit (so an unfilled shift is always worse than any unfairness);
3. smaller terms: Friday twilight kept with that weekend (bonus), splits nobody needed (`weight_splits`), honoured requests (reward), prefer-off days worked, extra public-holiday shifts,
   and `weight_fy2_split` (each FY2's hours before `offset_start` should be the same share of their total as the days before it are of the rota).

`credit_` gives anyone not on a rota the mean for it (`take_the_mean`), so skipping nights is never rewarded. The cost is recomputed in full on every move.

## 6. The search (`solve_`, `anneal_`)

`restarts` times: `construct_`, `repair_`, `anneal_` (moves: honour an unmet request, reassign a unit, swap two people, change how a block is split), `repair_`; the cheapest state wins.
The temperature schedule follows whichever is further on, iterations or the clock, and the clock budget is `search_time_limit_seconds` capped at 270 s (the Apps Script limit is 6 minutes).

## 7. DOC (`docPass_`)

Not part of the annealing. After the main shifts are fixed: pass 1 gives each weekday's DOC to that day's twilight person if eligible (public holidays: always), pass 2 gives gaps to whoever has the lowest
DOC per DOC WTE, pass 3 rebalances. Eligibility (`docEligible_`): the person's `Monday_doc`..`Friday_doc` flag, the DOC grade bar, not on leave, not on nights, not on a rest day.

## 8. Outputs (`makeOutputs_`, `writeOutputs_`)

- `rota_output` columns follow `shift_types_to_include`. The zero column is formulas pointing at the cell that causes each rest day (`zero_as_cell_references`), built from `s.zApp` (the rest days applied
  per unit); pre-days point at the first day's cell of the piece, post-days at the last day's.
- From `offset_start`, FY2 rows are written by `outName_` as `new_FY2 1`, `new_FY2 2` ... (the label is the `fy2_new_label` rule; blank keeps names).
- `fairness_summary` holds per-person totals, the request / preference / conflict reports, warnings and a note of the split blocks and the FY2 before/after shares.
- `validate_` re-checks the finished rota against every hard rule separately from `conflict_`; any problem is listed in the pop-up and the summary.

## 9. Helper scripts

All read the sheets as they are now (not the engine state), so they work after hand edits. Each has a pure planning function (testable in Node) and a thin function that writes to the sheet.

- `dynamic_count_setup.gs` - `dcPlan_` builds the table as formulas (no values), including the "WTE in rota" scaling of FY2s, one `new_FY2 n` row per FY2, and the green / red rules on column I or K (`dcLoadFormulas_`).
- `refresh_zeros.gs` - `rzPlan_` rebuilds the zero column from the names in `rota_output`, using the same rest-day rules (including joined runs).
- `reset_format.gs` - `rfPlan_` plans the colours: one fill per heading, public-holiday rows yellow on date / DOTW / day_num only, holidays read from `other_variables`.
- `split_highlight.gs`, `leave_highlight.gs` - colour split blocks and leave / prefer-off clashes.

## 10. Legacy and known limits

- The R script `rota_all_v2026_3.R` is frozen. Behaviour differences from the Apps Script version are not tracked.
- The search can miss coordinated two-block split combinations needed for some requests.
- Leave-aware balancing exists only in `dynamic_count`'s adjusted columns, not in the optimiser.
- The raw "% OOH load /WTE" column in `dynamic_count` is not FY2-adjusted; the adjusted column is the one to use for FY2s.
- Sheets API calls (writing, colouring, menus) have only ever been exercised by running them in a real spreadsheet, never in tests.
