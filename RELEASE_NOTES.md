# Release notes

## 0.0.2 (2026-12-01)

- `zhsm` opens the editor in a window of its own again, like the Python version: Chrome or Edge in app mode, or a tab of the default browser if neither is installed. Unlike the Python version, closing the window doesn't stop zhsm; stop it with `Ctrl+C` in its console. `--server-only` (`-s`) opens no window.
- Starting zhsm while another zhsm serves on the port opens another editor window on the running one instead of failing, so each drawing can have its own window and taskbar button.
- The `serve` options work without `serve` (`zhsm --port 8081`).
- The editor's default port is 27182 instead of 8080, which other development servers often use. Since zhsm opens the editor itself, the address rarely needs typing; `--port` still chooses another one.
- Drawings made with older versions have a `__top__` state about 200 million units wide, which shows an artifact in the top left corner when zoomed out. The editor now shrinks it to the size new drawings get (20000 × 20000) when such a drawing is opened, unless a state lies outside that area, and saving keeps the change. The drawings in the documentation are fixed.

## 0.0.1 (2026-11-29)

The first release of zhsm: a rewrite in Zig of the code generator (`cgen`) and the drawing editor of [chsm](https://github.com/jszeman/chsm). Existing drawings, `.chsm` project settings and templates work without changes. These notes list what is different from the Python version.

### Installation and startup

- zhsm is a single executable. It no longer needs Python, Eel, Jinja2, docopt or tkinter, and the editor and the built-in templates are built into it.
- The [Releases](https://github.com/jszeman/zhsm/releases) page has a zip with `zhsm.exe` for Windows. On Linux and macOS, build it with Zig 0.16 (`zig build`). On Linux the file dialogs need `zenity`.
- `zhsm` starts the editor's web server at http://127.0.0.1:8080; open that address in a browser. The Python version opened its own app window on a random port and quit when that window was closed. zhsm keeps running until you stop it (`Ctrl+C`).
- `--host` and `--port` change the address (`zhsm serve --port 8081`). If the port is in use, for example by another zhsm, zhsm says so and exits instead of starting a second editor on the same port.

### Command line

- `zhsm gen [--dump-ir] FILE...` runs the code generation jobs of each file and prints one line per job: `OK`, or `FAILED` with the reason. The exit code is 1 if anything failed.
- The old options `-c`, `-d` and `-s` still work (`zhsm -c -d main.c`), so batch files like `chsm.bat` only need the program name changed.

### Code generation

- The Internal Representation (IR) and the generated code are the same as the Python version's. The tests compare them byte for byte with the Python generator's output, for the CRF test machines and the tutorial projects.
- The project settings work the same way: `.chsm/<name>.json` or `.chsm/settings.json` in the file's folder or a parent, the same job fields, the built-in templates searched first, and paths relative to the opened file.
- Each job reports its own result, and the other jobs still run after one fails. The Python version stopped at the first error and printed a traceback to the console.
- Errors in the drawing's text report the state or transition, the line and the column. In the editor, the faulty state or transition is also highlighted and selected.
- A job with `insert` fails if the output file or one of the marks is missing. The Python version only logged this and left the file unchanged.
- Generated files keep the line endings of the file they replace, and new files get LF line endings. The Python version always wrote the platform's line endings (CRLF on Windows).
- Templates are rendered by a Jinja engine built into zhsm instead of Python's Jinja2. It renders the built-in and the tutorial templates exactly like Jinja2, but it doesn't support every Jinja2 feature, so check the output of your own templates. A template syntax error fails the job with the template name, the line and the reason, and the output file is left unchanged.

### Drawing language

New in the text of states and transitions:

- `[not g()]` negates a guard. The IR marks such guards with `guard_neg`, and the built-in C templates generate `if (!g())`.
- `SIG/+ f()` extends the handler that the parent state has for the same event instead of replacing it: the parent's functions run first, then the child's. The IR marks it with `extend_super`.
- `//` starts a comment that lasts until the end of the line.

[Chapter 1](doc/ch1_anatomy_of_a_state_machine/sm.md) of the documentation describes them.

### Editor

New:

- A Messages panel at the bottom shows the results of opening, saving and code generation, which the Python version only wrote to its console. Clicking an error shows its location in the drawing again. The `` ` `` key shows or hides the panel.
- A light and a dark theme. The editor follows the system setting until you choose one.
- `Ctrl+Shift+Click` on a transition redraws the whole transition from a new start, keeping its label.
- `Alt+Click` on a straight transition puts its corner and its label in the middle.
- While a transition is redrawn, the original stays visible, faded, until the new one is finished. `Escape` puts the original back; before, `Escape` deleted a transition that was being redrawn.
- While a transition is drawn, the wheel zooms and scrolls, and the view pans when the pointer reaches the edge of the drawing.
- A Fit all button zooms and pans to show the whole drawing.
- In the Label field, `Enter` applies the change. In the Text field, `Ctrl+Enter` applies it, `Tab` and `Shift+Tab` indent and unindent, and `Enter` keeps the line's indentation. After a `{`, the next line is indented one level more, and a `}` on an empty line moves back one level.
- Open, Code gen, Save, Reset and Apply are icon buttons. Hovering over the file name shows its full path.
- The bottom of the sidebar shows zhsm's version and links to the documentation.
- The pointer shows when a mode is active, such as drawing or deleting a transition.

Fixed:

- Moving a segment, a state or an initial state could leave a transition with a diagonal segment or with an end detached from its state.
- A `Shift+Click` on a transition's corner could leave the drawing inconsistent and the editor unresponsive. Drawings saved in that state are repaired when they are opened. If an editor action fails, it is reported in the Messages panel and the drawing is redrawn, instead of the editor stopping.

### Documentation

The README and the tutorial chapters come from the chsm project, updated for zhsm. They are in [doc](doc/index.md), with a new [reference page](doc/reference.md) for the editor's keys, the project settings and the command line. The tutorial's Python and C templates were fixed, and their projects regenerated with zhsm.

### Known limitations

- Opening a source file (such as `main.c`) whose drawing doesn't exist yet fails. Save the drawing first, as [Chapter 5](doc/ch5_refactor_switch_case_machine/c_switch_case_refactor.md) describes.
- Only a Windows executable is published.
