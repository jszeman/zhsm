"""Generate golden IR fixtures from the old Python chsm code generator.

Usage:
    python tools/gen_golden.py [CHSM_ROOT] [OUT_DIR]

CHSM_ROOT defaults to old_project/chsm, OUT_DIR to src/test_data/golden.

For every drawing (.html with embedded JSON) under CHSM_ROOT this writes:
    <name>.drawing.json  - {"data": <drawing>}, the input format of IR.process
    <name>.ir.json       - the IR produced by hsm.StateMachine

For every job in a .chsm/settings.json under CHSM_ROOT it also writes:
    render/<name>__<template>.job.json - drawing case, template, params
    render/<name>__<template>.out      - the output rendered by Python jinja2
and copies the templates to src/test_data/templates/{builtin,<project>}.

Sets in the Python IR (user_funcs, ...) are emitted as sorted lists so the
fixtures are deterministic. The same is done before rendering, because
Python's set iteration order changes between runs.
"""
import json
import re
import sys
import shutil
import logging
import jinja2
from copy import deepcopy
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
CHSM_ROOT = Path(sys.argv[1]) if len(sys.argv) > 1 else REPO / 'old_project' / 'chsm'
OUT_DIR = Path(sys.argv[2]) if len(sys.argv) > 2 else REPO / 'src' / 'test_data' / 'golden'
TEST_DATA = OUT_DIR.parent
TEMPLATE_OUT = TEST_DATA / 'templates'
BUILTIN_TEMPLATES = CHSM_ROOT / 'cgen' / 'templates'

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


def sorted_sets(data):
    return {k: sorted(v) if isinstance(v, (set, frozenset)) else v for k, v in data.items()}


def write(path: Path, text: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding='utf-8', newline='\n')


def gen_ir():
    """Return {html path: (case name, drawing, IR data)} for all drawings."""
    cases = {}
    failed = 0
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

        write(OUT_DIR / f'{name}.drawing.json', json.dumps({'data': model}, indent=2))
        write(OUT_DIR / f'{name}.ir.json', json.dumps(data, indent=2, default=to_jsonable))
        print(f'ok   {name}')
        cases[html.resolve()] = (name, model, data)

    print(f'{len(cases)} IR cases generated, {failed} failed')
    return cases


def copy_templates(src_dir: Path, key: str):
    for t in sorted(src_dir.glob('*.jinja')):
        dst = TEMPLATE_OUT / key / t.name
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(t, dst)


def gen_render(cases):
    """Render every job of every .chsm/settings.json with Python jinja2."""
    copy_templates(BUILTIN_TEMPLATES, 'builtin')
    ok = 0
    for settings in sorted(CHSM_ROOT.rglob('.chsm/settings.json')):
        cfg_dir = settings.parent
        project_dir = cfg_dir.parent
        project_key = '_'.join(p for p in project_dir.relative_to(CHSM_ROOT).parts if p != 'project')
        copy_templates(cfg_dir, project_key)

        config = json.loads(settings.read_text(encoding='utf-8'))
        for file_cfg in config.values():
            drawing = Path(file_cfg['drawing']).name
            matches = [h for h in cases if h.name == drawing and project_dir.resolve() in h.parents]
            if len(matches) != 1:
                print(f'SKIP {project_key}/{drawing}: {len(matches)} matching drawings')
                continue
            case, model, ir = cases[matches[0]]

            # Same search order as chsm_backend.py: built-in templates first.
            search = ['templates/builtin', f'templates/{project_key}']
            env = jinja2.Environment(
                loader=jinja2.FileSystemLoader([str(TEST_DATA / p) for p in search]),
                trim_blocks=True, lstrip_blocks=True)

            for job in file_cfg.get('jobs', []):
                data = sorted_sets(ir)
                data['template_params'] = job.get('template_params', {})
                raw = job.get('raw_data', False)
                if raw:
                    data['raw_data'] = model

                job_name = f'{case}__{Path(job["template"]).stem}'
                try:
                    out = env.get_template(job['template']).render(data=data)
                except Exception as e:
                    print(f'FAIL {job_name}: {type(e).__name__}: {e}')
                    continue

                write(OUT_DIR / 'render' / f'{job_name}.job.json', json.dumps({
                    'drawing': f'golden/{case}.drawing.json',
                    'template': job['template'],
                    'search_path': search,
                    'template_params': job.get('template_params', {}),
                    'raw_data': raw,
                }, indent=2))
                write(OUT_DIR / 'render' / f'{job_name}.out', out)
                print(f'ok   {job_name}')
                ok += 1
    print(f'{ok} render cases generated')


def main():
    logging.basicConfig(level=logging.WARNING)
    cases = gen_ir()
    gen_render(cases)


if __name__ == '__main__':
    main()
