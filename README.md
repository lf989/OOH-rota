# Out-of-hours rota builder

Google Apps Script that builds a trainee rota (nights, weekend days, twilights and DOC) in a Google Sheet, with fairness checks.

- Start with `START_HERE.txt`, then `docs/README.md`.
- The scripts are saved as `.gs.txt` so they can be read by tools that refuse `.gs`. To use one, copy its text into the Apps Script editor.
- Tests: `node docs/tests/run_tests.js data/inputs_v3_3_scrambled_leave.json` (needs Node, no packages).
- Example workbooks in `data/` have fictional names. Never add real staff data to this repository.
