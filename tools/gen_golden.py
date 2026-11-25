"""Generate golden IR fixtures from the old Python chsm code generator.

Usage:
    python tools/gen_golden.py [CHSM_ROOT] [OUT_DIR]

CHSM_ROOT defaults to old_project/chsm, OUT_DIR to src/test_data/golden.

For every drawing (.html with embedded JSON) under CHSM_ROOT this writes:
    <name>.drawing.json  - {"data": <drawing>}, the input format of IR.process
    <name>.ir.json       - the IR produced by hsm.StateMachine

Sets in the Python IR (user_funcs, ...) are emitted as sorted lists so the
fixtures are deterministic.
"""
import json
import re
import sys
import logging
from copy import deepcopy
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CHSM_ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else REPO / 'old_project' / 'chsm'
OUT_DIR = Path(sys.argv[2]) if len(sys.argv) > 2 else REPO / 'src' / 'test_data' / 'golden'

sys.path.insert(0, str(CHSM_ROOT / 'cgen'))
from hsm import StateMachine  # noqa: E402

JSON_RE = re.compile(r"\<pre id='chsm-json-data'\>\n(?P<json>.+)\<\/pre\>", re.DOTALL)


def to_jsonable(o):
    if isinstance(o, (set, frozenset)):
        return sorted(o)
    if isinstance(o, tuple):
        return list(o)
    raise TypeError(f'Not serializable: {type(o)}')


def case_name(html: Path) -> str:
    rel = html.relative_to(CHSM_ROOT).with_suffix('')
    parts = [p for p in rel.parts if p not in ('doc', 'project')]
    return '_'.join(parts)


def main():
    logging.basicConfig(level=logging.WARNING)
    OUT_DIR.mkdir(parents=True, exist_ok=True)
    ok = failed = 0
    for html in sorted(CHSM_ROOT.rglob('*.html')):
        if 'templates' in html.parts:
            continue
        m = JSON_RE.search(html.read_text(encoding='utf-8'))
        if not m:
            continue
        name = case_name(html)
        model = json.loads(m.group('json'))
        try:
            sm = StateMachine(deepcopy(model))
        except Exception as e:  # keep going, report at the end
            print(f'FAIL {name}: {type(e).__name__}: {e}')
            failed += 1
            continue

        data = dict(sm.data)
        data['template_params'] = {}

        (OUT_DIR / f'{name}.drawing.json').write_text(
            json.dumps({'data': model}, indent=2), encoding='utf-8', newline='\n')
        (OUT_DIR / f'{name}.ir.json').write_text(
            json.dumps(data, indent=2, default=to_jsonable), encoding='utf-8', newline='\n')
        print(f'ok   {name}')
        ok += 1

    print(f'{ok} generated, {failed} failed')


if __name__ == '__main__':
    main()
