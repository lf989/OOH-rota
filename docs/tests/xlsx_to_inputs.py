"""
xlsx_to_inputs.py - turn a rota workbook into the JSON that run_tests.js reads.

    python3 xlsx_to_inputs.py workbook.xlsx inputs.json

Needs openpyxl (pip install openpyxl). Reads the cached values of fixed_availability, variable_availability, other_variables and
positive_work_requests (so open and save the workbook in Excel / Sheets-export first if it was made by a script and has no cached values).
Dates become 'YYYY-MM-DD' text, blanks become '', headers keep their "(LIVE)" / "(reference only)" tags, which the scripts strip.
"""
import datetime, json, sys
import openpyxl

def conv(v):
    if isinstance(v, datetime.datetime): return v.strftime('%Y-%m-%d')
    return '' if v is None else v

def table(wb, name, keycol=0):
    rows = [[conv(c) for c in r] for r in wb[name].iter_rows(values_only=True)]
    hdr = rows[0]
    while hdr and hdr[-1] == '': hdr = hdr[:-1]
    out = [hdr]
    for r in rows[1:]:
        r = r[:len(hdr)]
        if name == 'other_variables':
            if any(x != '' for x in r): out.append(r)       # other_variables has several independent tables side by side
        elif r[keycol] != '':
            out.append(r)
    return out

if __name__ == '__main__':
    if len(sys.argv) != 3: sys.exit(__doc__)
    wb = openpyxl.load_workbook(sys.argv[1], data_only=True)
    inp = {'fixed': table(wb, 'fixed_availability'), 'variable': table(wb, 'variable_availability'), 'other': table(wb, 'other_variables')}
    if 'positive_work_requests' in wb.sheetnames: inp['requests'] = table(wb, 'positive_work_requests')
    json.dump(inp, open(sys.argv[2], 'w'))
    print({k: len(v) for k, v in inp.items()})
