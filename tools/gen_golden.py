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
and copies the templates to src/templates (built-in, embedded in the
binary) and src/test_data/templates/<project>.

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
BUILTIN_OUT = REPO / 'src' / 'templates'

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


def copy_templates(src_dir: Path, dst_dir: Path):
    for t in sorted(src_dir.glob('*.jinja')):
        dst = dst_dir / t.name
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(t, dst)


def gen_render(cases):
    """Render every job of every .chsm/settings.json with Python jinja2.

    Returns {(settings path, entry name, job index): rendered text}."""
    copy_templates(BUILTIN_TEMPLATES, BUILTIN_OUT)
    rendered = {}
    ok = 0
    for settings in sorted(CHSM_ROOT.rglob('.chsm/settings.json')):
        cfg_dir = settings.parent
        project_dir = cfg_dir.parent
        project_key = '_'.join(p for p in project_dir.relative_to(CHSM_ROOT).parts if p != 'project')
        copy_templates(cfg_dir, TEMPLATE_OUT / project_key)

        config = json.loads(settings.read_text(encoding='utf-8'))
        for entry_name, file_cfg in config.items():
            drawing = Path(file_cfg['drawing']).name
            matches = [h for h in cases if h.name == drawing and project_dir.resolve() in h.parents]
            if len(matches) != 1:
                print(f'SKIP {project_key}/{drawing}: {len(matches)} matching drawings')
                continue
            case, model, ir = cases[matches[0]]

            # Same search order as chsm_backend.py: built-in templates first.
            # "@builtin" stands for the templates embedded in the binary.
            search = ['@builtin', f'templates/{project_key}']
            env = jinja2.Environment(
                loader=jinja2.FileSystemLoader([str(BUILTIN_OUT), str(TEST_DATA / search[1])]),
                trim_blocks=True, lstrip_blocks=True)

            for job_index, job in enumerate(file_cfg.get('jobs', [])):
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
                rendered[(settings, entry_name, job_index)] = out
                print(f'ok   {job_name}')
                ok += 1
    print(f'{ok} render cases generated')
    return rendered


# Projects copied as end-to-end fixtures: (fixture name, project directory).
PROJECTS = [
    ('ch2', 'doc/ch2_minimal_python_codegen/project'),
    ('ch5', 'doc/ch5_refactor_switch_case_machine/project'),
    ('crf_test', 'crf/test'),
]


def find_entry(project_dir: Path, name: str) -> Path:
    found = [p for p in project_dir.rglob(name) if '.chsm' not in p.parts and 'build' not in p.parts]
    if len(found) != 1:
        raise RuntimeError(f'{len(found)} candidates for entry {name} in {project_dir}')
    return found[0]


def marker_lines(lines, insert):
    """(start, end) line indices of an insert job's markers, or None."""
    start = next((i for i, l in enumerate(lines) if insert['start_mark'] in l), None)
    if start is None:
        return None
    end = next((i for i in range(start + 1, len(lines)) if insert['end_mark'] in lines[i]), None)
    return None if end is None else (start, end)


def gen_projects(rendered):
    """End-to-end fixtures: input/ is the project before code generation,
    expected/ the files the jobs must produce, case.json the entry files."""
    for name, rel in PROJECTS:
        project_dir = CHSM_ROOT / rel
        out_dir = TEST_DATA / 'projects' / name
        if out_dir.exists():
            shutil.rmtree(out_dir)
        inp, exp = out_dir / 'input', out_dir / 'expected'

        def copy_in(src: Path, data=None):
            dst = inp / src.relative_to(project_dir)
            dst.parent.mkdir(parents=True, exist_ok=True)
            if data is None:
                shutil.copyfile(src, dst)
            else:
                dst.write_bytes(data)

        settings = project_dir / '.chsm' / 'settings.json'
        for f in sorted((project_dir / '.chsm').iterdir()):
            copy_in(f)

        entries = []
        inputs = {}      # project file -> content to put into input/
        out_dirs = set()
        config = json.loads(settings.read_text(encoding='utf-8'))
        for entry_name, file_cfg in config.items():
            entry = find_entry(project_dir, entry_name)
            entries.append(entry.relative_to(project_dir).as_posix())
            inputs.setdefault(entry, entry.read_bytes())
            drawing = (entry.parent / file_cfg['drawing']).resolve()
            inputs.setdefault(drawing, drawing.read_bytes())

            for i, job in enumerate(file_cfg.get('jobs', [])):
                output = (entry.parent / job['output']).resolve()
                out_dirs.add(output.parent)
                text = rendered[(settings, entry_name, i)]
                if 'insert' in job:
                    # The committed file is the real output of the old
                    # generator. Empty its generated region for the input.
                    expected = output.read_bytes()
                    write_bytes(exp / output.relative_to(project_dir.resolve()), expected)
                    content = inputs.get(output, expected).decode('utf-8')
                    eol = '\r\n' if '\r\n' in content else '\n'
                    lines = content.split(eol)
                    start, end = marker_lines(lines, job['insert'])
                    generated = eol.join(lines[start + 1:end]).replace(eol, '\n')
                    if generated != text:
                        raise RuntimeError(f'{output}: committed region differs from the rendered text')
                    inputs[output] = eol.join(lines[:start + 1] + lines[end:]).encode('utf-8')
                else:
                    write_bytes(exp / output.relative_to(project_dir.resolve()), text.encode('utf-8'))

        for f, data in inputs.items():
            copy_in(f.resolve(), data)
        for d in out_dirs:
            if not any((inp / d.relative_to(project_dir.resolve())).glob('*')):
                write_bytes(inp / d.relative_to(project_dir.resolve()) / '.keep', b'')

        write(out_dir / 'case.json', json.dumps({'entries': entries}, indent=2))
        print(f'ok   project {name}')


def write_bytes(path: Path, data: bytes):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)


def main():
    logging.basicConfig(level=logging.WARNING)
    cases = gen_ir()
    rendered = gen_render(cases)
    gen_projects(rendered)


if __name__ == '__main__':
    main()
