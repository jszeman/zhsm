# Vendored vibe_jinja

Upstream: https://github.com/mlavergn/vibe-jinja, branch `mlavergn/zig-0.16.0`,
commit `b08d0cbc6be3cd0110949beb2ce5e3e91ce9ad78` (version 1.4.0, MIT license).

The copy is patched so it renders the CHSM templates the same way Python's
Jinja2 does. The render golden tests (`zig build test-render`) cover these
changes. Candidates for upstream pull requests:

- Dicts keep insertion order (`Dict.map` is a `StringArrayHashMap`), like
  Python dicts. Templates iterate IR objects without sorting.
- `dict.keys()` and `dict.values()` method calls (new `keys`/`values`
  filters, allowed as dict methods).
- `'sep'.join(iterable)` method call on strings, in both the bytecode VM and
  the AST interpreter.
- `indent` filter: `width` (int or string) as positional or keyword argument,
  `first` and `blank` options, blank lines not indented by default.
- `sort` filter: the `reverse`, `case_sensitive` and `attribute` keyword
  arguments were ignored. Items without the attribute compare equal, so the
  stable sort keeps their order (e.g. `dict.items() | sort(attribute='x')`).
- Floats print like Python's `str()`: `295.0`, `1e+16`, `1.5e-05`, `nan`.
- Syntax errors stop parsing. The parser used to skip the broken statement
  ("error recovery"), so a missing `{% endfor %}`, an unclosed `{{` or
  `{% if %}` rendered as empty output without an error. Now the first error
  fails `fromString`, and `Environment.last_syntax_error` has its line,
  column and message. Also, like Jinja2: a missing `{% endif %}`, unknown or
  stray block tags (e.g. `{% endfro %}`) and unknown filter names (checked
  at parse time) are syntax errors.

Changed files: `src/value.zig`, `src/value_format.zig`, `src/filters.zig`,
`src/filter_support.zig`, `src/environment.zig`, `src/compiler.zig`,
`src/bytecode_vm.zig`, `src/parser.zig`. Patched places are marked with "vendored patch".
Template-level tests for all patches are in `src/render.zig` of the parent
project.

Not patched here: the `trim_blocks`/`lstrip_blocks` settings are still
ignored by the lexer and newlines are not normalized. `src/render.zig` does
both on the template source.
