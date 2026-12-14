# Trainee out-of-hours rota - code base guide

A Google Sheets rota builder written in Apps Script. It allocates **nights, weekend days and twilights** (plus **DOC**, day on call) to trainees,
fairly (hours per WTE first, then weekends, then shift types), within hard rules (leave, grade start-up rules, rest days, limits in a row).
It is one workbook plus a handful of script files pasted into the sheet's Apps Script project. There is no server, no build step and no package.

**About file names.** Some tools refuse to read `.gs` files, so this package ships every script with `.txt` added (for example `rota_v8.gs.txt`). They are exactly the Apps Script code. This documentation refers to them without the `.txt` (`rota_v8.gs`). To use one, paste its contents into a file of that name in the Apps Script project (or remove the `.txt` from the name). Search results, errors and tests all refer to the same code.

Read this file first, then [ARCHITECTURE.md](ARCHITECTURE.md). The history of how the code got here is in [CHANGELOG.md](CHANGELOG.md). Before changing the engine read [ENGINE_RULES.md](ENGINE_RULES.md). To check a change, see [TESTING.md](TESTING.md).

## The files

| File | What it is | Runs from |
|---|---|---|
| `rota_v8.gs` | The engine and the main entry point `generateRota()`. Also the **only** `onOpen()` (the "Rota" menu). About 1,500 lines. | Rota menu > Generate rota |
| `dynamic_count_setup.gs` | Builds the `dynamic_count` sheet: counts, OOH hours, % load per WTE, adjusted load, colour rules, FY2 rows | Rota menu > Set up dynamic_count |
| `refresh_zeros.gs` | Rewrites the zero (rest-day) column of `rota_output` as cell references after hand edits | Rota menu > Refresh zero column |
| `reset_format.gs` | Puts the formatting of `rota_output` back to the standard look (column colours, holiday rows) | Rota menu > Reset rota_output format |
| `split_highlight.gs` | Colours blocks that were split between people | Rota menu > Highlight splits |
| `leave_highlight.gs` | Colours names that fall on leave (red) or prefer-off days (amber) | Rota menu > Highlight leave conflicts |
| `other_variables_updated.xlsx` | The settings sheet (`other_variables`) and its `guide` sheet - the live documentation of every setting | - |
| `rota_all_v2026_3.R` | The original R version. **Frozen; not maintained.** All new work is Apps Script only | - |
| `data/generic_rota_111226_v3_3_scrambled_leave.xlsx` | A complete working example workbook with fictional names (all input sheets, plus a rota, summary and `dynamic_count`). Its leave requests (`variable_availability`) are scrambled and anonymised. Its `rota_output`, `fairness_summary` and `dynamic_count` sheets are old output until the rota is re-run. Import into Google Sheets (File > Import) to use | - |
| `data/inputs_v3_3_scrambled_leave.json` | The input sheets of that workbook as JSON, ready for the Node tests (29 of 29 pass) | - |
| `docs/` | This documentation and the Node tests | - |

Older versions (`rota.gs`, `rota_v4` to `rota_v7.gs`, `*_before_*.gs`) are backups only. Do not add them to a Sheets project: Apps Script files share one global namespace, so
two versions of the same function would clash.

## The sheets (inputs and outputs)

| Sheet | Direction | Contents |
|---|---|---|
| `fixed_availability` | in | One row per person: `staff_name`, `grade`, `new_starter`, `nights_start`, `WTE`, flags for which shifts they do (`nights`, `weekends`, `Monday_tl`..`Friday_tl` twilight days, `Monday_doc`..`Friday_doc`), limits in a row |
| `variable_availability` | in | One row per day, one column per person: 1 = leave (hard), a fraction such as 0.5 = would rather be off (soft cost) |
| `positive_work_requests` | in (optional) | Same layout as `rota_output`: a name on a date in a shift column asks to WORK that shift |
| `other_variables` | in | Dates, public holidays, which shift types are on, grade order, settings and weights, and the `shift_*`, `block_*` and `rule_*` definition tables. Columns tagged "(LIVE)" are read by the scripts; "(reference only)" are notes |
| `rota_output` | out | `date`, `DOTW`, `day_num`, then one column for each shift type listed in `shift_types_to_include` (nights, weekends, twilights, DOC, zero) |
| `fairness_summary` | out | Per-person totals, request report, warnings, search cost |
| `dynamic_count` | out | Live counts and loads, built by `dynamic_count_setup.gs` |

## Glossary

- **WTE** - whole time equivalent (1.0 = full time). Loads are always "per WTE".
- **OOH hours** - hours of nights + weekend days + twilights (hours per shift come from `shift_hours_per_day`). DOC is not part of OOH.
- **Shift codes** - `1` weekend days, `2` nights, `3` twilights (also the allocation order). DOC and zero are not codes.
- **Day numbers** - `d = 1` is `start_date`; the rota has `N` days. The flat arrays are indexed `person * W + d`.
- **Unit** - the thing the engine assigns to a person: a run of nights, a run of weekend days, or one twilight. Kinds: `wd_nights` (Mon-Thu), `wk_nights` (Fri-Sun), `wk_days` (Sat-Sun), `twi`.
- **Block** - a stretch that can be covered whole or **split** between people. `blocks[b].units[option]` lists the units for each split option (`2+2`, `3+1` ...). A twilight is a block of one unit.
- **Zero / rest day** - a day a person must not work after (or before) a block. Patterns come from `block_zero_pre` / `block_zero_post`. The zero column of `rota_output` lists who is resting.
- **Joined run** - a weekday-night piece ending Thursday and a weekend-night piece starting Friday held by the same person count as one run (`nights_joined` block row).
- **Tolerance / CI** - minimum days between two shifts, and which other shift types it applies to (`shift_tolerance_days`, `shift_spaces_against`).
- **take_the_mean** - someone not on the nights (or weekends) rota is credited the mean for it, so skipping a shift is not rewarded by the cost.
- **Grid / start-up groups** - `FY2`, `other_new` (new starter), `gp` (GPST1/GPST2), `old_hand`. `m.grid[shift][group][day-1]` says whether that group may work that shift on that day (the FY2, new-starter and DOC bars).
- **Rota start** - rotas only ever start on the first Wednesday of February or the first Wednesday of August. The code relies on this: it decides whether FY2s are new at the start from the month (February = no, anything else = yes).
- **offset_start** - the FY2 changeover date (third entry of `date_range`; April for a February rota, December for an August rota). From that day FY2 rows are written as `new_FY2 1`, `new_FY2 2` ... in `rota_output`, and the FY2 start-up bars apply again.
- **DOC** - day on call, Mon-Fri only, allocated after everything else by `docPass_`; follows the twilight person where possible.
- **Nested rota** - `nested` = 1 or 2: this rota covers alternate Fri-Thu fortnights of nights; the other fortnights show as "sister rota".
- **Sense check** - on `dynamic_count`, nights must equal twilights + weekend days.

## Conventions

- Names ending in `_` are internal (`place_`, `cost_`); public entry points have no underscore (`generateRota`).
- Every function that does not touch a spreadsheet is pure (inputs in, values out) so it can be run in Node. Sheet reading and writing is kept in a thin outer layer
  (`generateRota`, `writeOutputs_`, `dcSetup`, `refreshZeros`, `rfResetFormat`). Keep it that way: it is what makes the code testable.
- Helper scripts prefix every global with their own prefix (`dc`, `rz`, `rf`, `splitCheck`, `leaveCheck`) because all `.gs` files share one global scope.
- Settings are read from the sheet, not typed into the code. When adding a rule, add it to `other_variables` (and the guide) rather than to the script.
- Plain-English error messages: anything wrong with the user's sheet is thrown as an `Error` from `buildConfig_` so the run stops before writing anything.
- Do not use anything newer than the Apps Script V8 runtime supports well; the code is deliberately plain ES5-style JavaScript (`var`, `function`).

## Staff who start part-way through a rota

There is no start date per person. Someone who joins mid-rota is handled with leave (`1`) in `variable_availability` for the days they are not yet there (a fraction such as 0.5 makes it a soft preference instead). This also keeps them off DOC.

## Limits to keep in mind

- Apps Script stops a run after **6 minutes**; the search is capped at 270 seconds (`SAFE_TOTAL_SECONDS`).
- Scripts that call the Sheets API (`writeOutputs_`, colouring, menus) can only be tested by running them in a real spreadsheet; the planning functions can be tested in Node.
- The search is randomised (`random_seed`). Two runs with different seeds give different rotas; tests check rules, not exact rotas.
