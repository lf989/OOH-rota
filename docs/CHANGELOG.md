# Changelog and design decisions

Newest first. This records why the code is the way it is, so it is not undone by accident. Dates are 2026.

## December 2026 (Apps Script v8)

- **Example data in the package.** `data/generic_rota_111226_v3_3_scrambled_leave.xlsx` (a full working workbook with fictional names; leave requests scrambled and a name anonymised) and `data/inputs_v3_3_scrambled_leave.json` (its inputs for the tests). The tests pass on it (29 of 29). Only this anonymised copy is included, so the package can be shared.
- **FY2 start-up rules, DOC bar.** The FY2 DOC start-up bar now follows the same February rule as nights, weekends and twilights (December starters are not barred at the start of a February rota). Rotas start on the first Wednesday of February or August only.
- **Documentation and tests.** Added `docs/` (README, ARCHITECTURE, ENGINE_RULES, TESTING, this file), `docs/tests/run_tests.js` (29 checks in Node) and `xlsx_to_inputs.py`. Doc comments added to the main functions of `rota_v8.gs`.
- **weight_fy2_split** (setting, default 0 in the script, 5 in the sheet). Penalises an FY2 whose hours before `offset_start` are not the same share of their total as the days before it are of the rota. Measured over 8 seeds: weight 5 cost nothing measurable, 1 and 20 were worse. Without it the engine balances each FY2 over the whole rota and the before/after split could be very uneven.
- **dynamic_count colours.** The cell to look at on each row is green when the load is within 96-104 and red outside: column I (% OOH load /WTE) for most people, column K (adjusted % load) for FY2s, new_FY2 rows and anyone not on the nights or weekends rota.
- **dynamic_count WTE total** (column B) counts real staff only; the new_FY2 rows would otherwise double count the FY2s' WTE. Column N, "WTE in rota", is the WTE scaled for FY2s.
- **Numbered new FY2s.** From `offset_start`, FY2 rows are written `new_FY2 1`, `new_FY2 2` ... (the label is the `fy2_new_label` rule; numbering follows the FY2 rows in `fixed_availability`). `dynamic_count` has one row per new FY2 with WTE = their FY2's WTE x the share of the rota after the changeover (so a 0.8 WTE FY2 gives 0.52, not 0.65). `refresh_zeros` maps the numbered labels back to staff. The user chose numbering over a single pooled row so the labels can later be replaced with real names.
- **Start-up rules as rules.** The 28 / 19 / 5 / 14 / 3 day counts, and the GPST DOC bar, are `rule_name` rows in `other_variables` (`fy2_bar_*`, `new_starter_bar_*`, `gp_bar_doc`). DOC start-up bar restored from the R script (FY2s, new starters, and GPST1 / GPST2). Fixed a bug where a missing `offset_start` doubled the FY2 bars.
- **reset_format.gs** and menu item "Reset rota_output format": column colours as in the user's workbook (nights `#c9daf8`, weekends `#d9ead3`, twilights `#fff2cc`, DOC `#e4d2db`), public-holiday highlight read from `other_variables` on date / DOTW / day_num only; a missing column is skipped silently.
- **Zero column as cell references** (`zero_as_cell_references`), `refresh_zeros.gs`, and **joined runs** (`nights_joined` block row): a Thursday piece and the Friday piece after it held by the same person are one run, with rest days before its first night and after its last.
- **Shift types not listed in `shift_types_to_include` are not allocated and get no column** (including DOC only). Tested for every combination.
- **Definition tables.** Settings moved into the `shift_*`, `block_*` and `rule_*` tables of `other_variables`; headings are tagged "(LIVE)" (read by the scripts) or "(reference only)". `grade_order` column; a mistyped grade aborts the run with a clear message.
- **Menu.** One "Rota" menu in `rota_v8.gs` (`onOpen`) for every script.

## Earlier

- Apps Script port of the R script `rota_all_v2026_3.R` (frozen; the R version is not maintained). Day on call (DOC), nested rotas, positive work requests, soft prefer-off days, `leave_vs_request` setting, public holiday cover, helper scripts (`leave_highlight`, `split_highlight`, `dynamic_count_setup`).

## Decisions the user made that should stay

- Fairness order: hours per WTE, then weekends, then shift types.
- Keep the workflow simple and consistent: settings in `other_variables`, one menu, no new columns unless needed.
- Apps Script only; no further R work.
- Leave and mid-rota starters are handled in `variable_availability`, not with per-person dates.
- Accepted: each FY2 is balanced over the whole rota (before and after the changeover together); `weight_fy2_split` refines the split.
