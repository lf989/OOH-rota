/**
 * Regression tests for the rota scripts. Plain Node.js (no packages): node run_tests.js inputs.json [--quick]
 *
 *   inputs.json   the sheets of a real workbook as JSON (make it with xlsx_to_inputs.py)
 *   --quick       short searches (2 restarts, 60,000 iterations); the default is 3 restarts, 150,000 iterations
 *
 * It loads the .gs files from the project folder (two folders up from here, or one; set SCRIPT_DIR to use another folder), runs the engine
 * on your data in several set-ups, and checks the things that must always be true. It does not touch Google Sheets.
 * A failed check prints FAIL and the exit code is 1. Search results vary with the random seed, so these checks test rules
 * (no hard-rule problems, no unfilled shifts, counters back to zero ...), never exact rotas.
 */
'use strict';
const fs = require('fs'), path = require('path');
// the .gs files sit two folders up (project/docs/tests/run_tests.js); one folder up also works (project/tests/run_tests.js)
const DIR = process.env.SCRIPT_DIR || [path.join(__dirname, '..', '..'), path.join(__dirname, '..')].find(d => (fs.existsSync(path.join(d, 'rota_v8.gs')) || fs.existsSync(path.join(d, 'rota_v8.gs.txt')))) || path.join(__dirname, '..', '..');
const args = process.argv.slice(2), quick = args.indexOf('--quick') >= 0, file = args.filter(a => a[0] !== '-')[0];
if (!file) { console.error('usage: node run_tests.js inputs.json [--quick]'); process.exit(2); }

function load(name) {                                   // run an Apps Script file as a CommonJS module (name.gs, or name.gs.txt as shared with tools that refuse .gs)
  const f = [name, name + '.txt'].map(n => path.join(DIR, n)).find(p => fs.existsSync(p));
  if (!f) throw new Error('cannot find ' + name + ' (or ' + name + '.txt) in ' + DIR);
  const code = fs.readFileSync(f, 'utf8'), mod = { exports: {} };
  new Function('module', 'exports', 'require', code)(mod, mod.exports, require);
  return mod.exports;
}
const R = load('rota_v8.gs'), DC = load('dynamic_count_setup.gs'), RZ = load('refresh_zeros.gs');
const base = JSON.parse(fs.readFileSync(file, 'utf8'));

// ------------------------------------------------------------------ helpers
const tag = h => String(h === null || h === undefined ? '' : h).replace(/\s*\((LIVE|reference only)\)\s*$/i, '').trim();
function clone(x) { return JSON.parse(JSON.stringify(x)); }
function colIdx(rows, name) { return rows[0].map(tag).indexOf(name); }
function setSetting(inp, label, value) {               // settings live in the setting_labs / setting_values columns of other_variables
  const o = inp.other, sl = colIdx(o, 'setting_labs'), sv = colIdx(o, 'setting_values');
  for (let i = 1; i < o.length; i++) if (String(o[i][sl]).trim() === label) { o[i][sv] = value; return; }
  const row = new Array(o[0].length).fill(''); row[sl] = label; row[sv] = value; o.push(row);
}
function setInclude(inp, list) {                       // shift_types_to_include
  const o = inp.other, c = colIdx(o, 'shift_types_to_include');
  for (let i = 1; i < o.length; i++) o[i][c] = '';
  list.forEach((v, k) => { if (k + 1 < o.length) o[k + 1][c] = v; else { const r = new Array(o[0].length).fill(''); r[c] = v; o.push(r); } });
}
function prepared(opts) {
  const inp = clone(base);
  setSetting(inp, 'search_restarts', quick ? 2 : 3);
  setSetting(inp, 'search_iterations', quick ? 60000 : 150000);
  setSetting(inp, 'search_time_limit_seconds', quick ? 30 : 60);
  setSetting(inp, 'random_seed', 1);
  if (opts && opts.include) setInclude(inp, opts.include);
  return inp;
}
let failures = 0, checks = 0;
function check(name, ok, detail) { checks++; if (!ok) failures++; console.log((ok ? 'ok   ' : 'FAIL ') + name + (detail ? '  - ' + detail : '')); }
const near = (a, b, e) => Math.abs(a - b) <= (e || 1e-6);

// ------------------------------------------------------------------ 1. baseline run
const inp = prepared();
const res = R.runRota_(inp, {});
const m = res.model, s = res.state;
check('baseline: no hard-rule problems', res.problems.length === 0, res.problems.slice(0, 3).join('; '));
check('baseline: no unfilled shifts', res.cost.unfilled === 0, 'unfilled = ' + res.cost.unfilled);
check('baseline: cost is repeatable', near(R.cost_(m, s), R.cost_(m, s)));

// ------------------------------------------------------------------ 2. place_ is exactly reversible, and order does not matter
{
  const fresh = R.newState_(m), order = [];
  fresh.opt.set(s.opt); fresh.act.set(s.act);          // which split of each block is in use is part of the state, not something place_ changes
  s.assign.forEach((p, ui) => { if (p >= 0) order.push([ui, p]); });
  const rng = R.makeRng_(7), shuffled = order.slice().sort(() => rng() - 0.5);
  shuffled.forEach(([ui, p]) => R.place_(m, fresh, ui, p, 1));
  const same = ['work', 'zero', 'zwk', 'nn', 'wd', 'tw', 'wkCount', 'hc'].every(k => Array.from(fresh[k]).every((v, i) => v === s[k][i]));
  check('place_: the same units placed in a different order give the same state', same);
  check('place_: the same state gives the same cost', near(R.cost_(m, fresh), R.cost_(m, s), 1e-6));
  shuffled.slice().sort(() => rng() - 0.5).forEach(([ui, p]) => R.place_(m, fresh, ui, p, -1));
  const zero = ['work', 'zero', 'zwk', 'nn', 'wd', 'tw', 'wkCount', 'hc', 'wk'].every(k => Array.from(fresh[k]).every(v => v === 0));
  check('place_: removing every unit puts every counter back to zero', zero);
  check('place_: running preference total returns to zero', near(fresh.prefTotal, 0, 1e-6));
  check('place_: no unit left assigned', Array.from(fresh.assign).every(v => v === -1));
}

// ------------------------------------------------------------------ 3. grade / start-up rules (FY2 bars, new starters, GPST DOC bar)
{
  let bad = 0, n = 0;
  for (let p = 0; p < m.S; p++) for (let d = 1; d <= m.N; d++) {
    const code = s.work[p * m.W + d]; if (!code) continue;
    n++; if (!m.grid[R_NAME(code)][m.gstart[p]][d - 1]) bad++;
  }
  check('grade grid: nobody works a day their start-up rule bars', bad === 0, bad + ' of ' + n + ' shifts break it');
  const fy2 = m.staff.filter(x => x.grade === 'FY2').length;
  console.log('     (' + fy2 + ' FY2 rows; changeover ' + (m.cfg.hasFy2Change ? 'on day ' + (m.fy2Last + 1) : 'not inside the rota') + ')');
  if (res.doc) {
    let badDoc = 0;
    for (let d = 1; d <= m.N; d++) { const p = res.doc.doc[d]; if (p >= 0 && !m.grid.DOC[m.gstart[p]][d - 1] && !m.hol[d]) badDoc++; }
    check('DOC grade rule: nobody on DOC on a day their DOC bar covers (public holidays excepted)', badDoc === 0, badDoc + ' breaches');
  }
}
function R_NAME(code) { return ['', 'weekends', 'nights', 'twilights'][code]; }

// ------------------------------------------------------------------ 4. outputs
{
  const head = res.out.rota[0], want = ['date', 'DOTW', 'day_num'];
  ['nights', 'weekends', 'twilights'].forEach(k => { if (m.cfg.on[k]) want.push(m.cfg.outName[k]); });
  if (m.cfg.docOn) want.push(m.cfg.outName.doc);
  if (m.cfg.zeroOn) want.push(m.cfg.outName.zero);
  check('rota_output: columns follow shift_types_to_include', JSON.stringify(head) === JSON.stringify(want), head.join(','));
  check('rota_output: one row per day', res.out.rota.length === m.N + 1);
  if (m.cfg.zeroOn && m.cfg.nights !== undefined || m.cfg.zeroOn) {
    const zi = head.indexOf(m.cfg.outName.zero);
    const rz = RZ.rzPlan_(res.out.rota, inp.fixed, inp.other);
    let diff = 0; for (let i = 1; i < res.out.rota.length; i++) if (String(res.out.rota[i][zi] || '') !== String(rz.formulas[i - 1] || '')) diff++;
    if (m.cfg.zeroRefs) check('refresh_zeros: rebuilds the engine\'s own zero column exactly', diff === 0, diff + ' rows differ');
  }
}

// ------------------------------------------------------------------ 5. dynamic_count plan and its sense check
{
  const plan = DC.dcPlan_(inp.fixed, inp.other, res.out.rota, 1000);
  check('dynamic_count: plan builds', plan.dynamic.length > m.S, plan.notes.join(' | ').slice(0, 120));
  const cols = DC.dcLoadFormulas_(2);
  check('dynamic_count: colour rules exist for columns I and K', !!(cols.I && cols.K && cols.I.green && cols.K.red));
}

// ------------------------------------------------------------------ 6. shift types switched off
[['nights'], ['weekends'], ['twilights'], ['nights', 'weekends'], ['nights', 'DOC'], ['DOC']].forEach(list => {
  const v = prepared({ include: list.concat(list.indexOf('DOC') < 0 ? ['zero'] : []) });
  let r2;
  try { r2 = R.runRota_(v, {}); } catch (e) { check('include ' + list.join('+'), false, e.message); return; }
  check('include ' + list.join('+') + ': 0 problems, 0 unfilled', r2.problems.length === 0 && r2.cost.unfilled === 0, r2.problems.slice(0, 2).join('; '));
  const cols = r2.out.rota[0];
  const wrong = ['nights', 'weekends', 'twilights'].filter(k => (cols.indexOf(r2.model.cfg.outName[k]) >= 0) !== (list.indexOf(k) >= 0));
  check('include ' + list.join('+') + ': a column only for the shifts listed', wrong.length === 0, wrong.join(','));
});

// ------------------------------------------------------------------ 7. FY2 split weight (only if there are FY2s and a changeover)
if (m.cfg.hasFy2Change && m.staff.some(x => x.grade === 'FY2')) {
  const share = m.fy2Last / m.N;
  const worst = r => Math.max.apply(null, r.cost.fy2Shares.map(x => Math.abs(x.pre - share)));
  const on = prepared(); setSetting(on, 'weight_fy2_split', 5);
  const off = prepared(); setSetting(off, 'weight_fy2_split', 0);
  const rOn = R.runRota_(on, {}), rOff = R.runRota_(off, {});
  check('weight_fy2_split = 5: no problems, nothing unfilled', rOn.problems.length === 0 && rOn.cost.unfilled === 0);
  check('weight_fy2_split = 5: FY2 before/after split is no worse than with 0', worst(rOn) <= worst(rOff) + 1e-9,
        'worst miss ' + (100 * worst(rOn)).toFixed(1) + ' vs ' + (100 * worst(rOff)).toFixed(1) + ' points');
}

console.log('\n' + (checks - failures) + ' of ' + checks + ' checks passed' + (failures ? ' - ' + failures + ' FAILED' : ''));
process.exit(failures ? 1 : 0);
