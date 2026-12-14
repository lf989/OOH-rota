# Testing

There are no unit tests for the spreadsheet calls (they need a real spreadsheet). Everything else - the whole engine, `dcPlan_`, `rzPlan_`, `rfPlan_` - runs in plain Node.js, so it can be checked automatically.

## Setup

The scripts may be named `rota_v8.gs` or, in the shared package, `rota_v8.gs.txt`; the test loader accepts either. Node.js is needed (see below).

1. Keep the project layout: the `.gs` files in the project folder and `docs/tests` below it (the tests look two folders up for `rota_v8.gs`), or set `SCRIPT_DIR` to the folder that holds the `.gs` files. Node.js is needed; nothing else for the tests themselves.
2. The package already contains `data/inputs_v3_3_scrambled_leave.json`, made from the example workbook `data/generic_rota_111226_v3_3_scrambled_leave.xlsx` (4 FY2s with a changeover on day 64, leave, requests, public holidays), so you can go straight to step 3 with that file. To use another workbook, make the input JSON from it (Python with `openpyxl`):

   ```
   python3 docs/tests/xlsx_to_inputs.py my_workbook.xlsx inputs.json
   ```

   Use the cached values of the workbook (open it and save it in Sheets / Excel first if it was made by a script). Use a workbook with some FY2s and a changeover inside the date range, a few leave days and requests: the tests cover more with richer data.
3. Run: `node docs/tests/run_tests.js data/inputs_v3_3_scrambled_leave.json --quick` (about 10 seconds). Without `--quick` the searches are longer. Exit code 0 = all passed.

## What it checks

- baseline run: 0 hard-rule problems, 0 unfilled shifts, cost is repeatable;
- `place_`: units placed in any order give the same state and cost; removing every unit puts every counter back to zero (the engine's most important invariant);
- start-up rules: nobody works a day that their grid bar (FY2, new starter, GPST DOC bar) covers; nobody on DOC on a barred day;
- `rota_output` columns follow `shift_types_to_include`; one row per day; `refresh_zeros` rebuilds exactly the engine's own zero column;
- `dynamic_count` plan builds and has colour rules;
- every combination of shifts switched off (nights only, weekends only, twilights only, nights + weekends, nights + DOC, DOC only): 0 problems, 0 unfilled, columns match;
- `weight_fy2_split`: still no problems, and the FY2 before / after split is no worse than with the weight at 0.

Search results vary with the seed, so tests check rules, never exact rotas. If a test fails only sometimes, run it with several seeds (`random_seed` in the settings) before concluding anything.

## Negative tests (do these when adding a rule)

A test that cannot fail is worthless. After adding a hard rule, temporarily break it (for example replace the new check by `if (false)`) and confirm a test fails, then restore it. The existing grid test was verified this way: disabling the grid check in
`unitReason_` makes "nobody works a day their start-up rule bars" fail with the number of shifts that break it.

## Adding a test

`run_tests.js` has `check(name, condition, detail)` and helpers `prepared()` (a copy of the inputs with quick search settings), `setSetting(inp, label, value)` and `setInclude(inp, list)`. Add a block near the matching section.
For a bug fix, add a test that fails on the old code first.

## By hand, in a real spreadsheet

Some things can only be checked in a real Google Sheet - after any change to `writeOutputs_`, menus, colouring or `dcSetup`, make a copy of the workbook, run the affected menu item and look at the result:
Generate rota (is `rota_output` right, is the summary right?), Set up dynamic_count (formulas evaluate, colours appear on the right cells), Refresh zero column, Reset rota_output format, the two highlight scripts.
