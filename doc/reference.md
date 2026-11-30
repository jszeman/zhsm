# Reference

This page collects the details the tutorial chapters only touch on: the editor's controls, the project settings, and the command line.

## The editor

`zhsm` starts a local web server at http://127.0.0.1:27182 and opens the editor in a browser window. The editor runs in the browser, but opening, saving and code generation happen in `zhsm`, on the computer it runs on.

### Toolbar

| Button | Action |
| --- | --- |
| Open (folder) | Opens a drawing (`.html`). It can also open a source file, such as `main.c`, if the [project settings](#project-settings) name a drawing for it: the editor then shows that drawing, and Save and Code gen work for the source file. |
| Code gen (`</>`) | Saves the drawing, then runs the code generation jobs of the opened file. The result of each job appears in the messages panel. |
| Save (floppy disk) | Saves the drawing. If no file is open yet, it asks where to save it first. |
| Fit all (four corners) | Zooms and pans so the whole drawing fits in the window. |
| Light/dark (moon or sun) | Switches between the light and the dark theme. Until you choose one, the editor follows the system setting. Saved drawings always use the light colors. |

The browser asks before you close or reload the page with unsaved changes.

### Label and Text

Clicking a state's header or a transition selects it, and the `Label` and `Text` fields show its title (or label) and text. `Apply` stores your changes in the drawing, `Reset` throws them away.

- `Enter` in the `Label` field and `Ctrl+Enter` in the `Text` field do the same as `Apply`.
- In the `Text` field, `Tab` indents (all selected lines, if there are several), `Shift+Tab` removes the indentation, and `Enter` keeps the indentation of the current line. After a line that ends with `{`, `Enter` indents one level more; a `}` typed on a line with only spaces removes one level.
- Clicking a function or signal name in the drawing shows its note in the `Text` field. Notes are saved as you type; see [data.notes](ch3_ir_reference/ir_ref.md#datanotes).

### Keys and mouse

The keys work while no text field has the focus. New states appear where the mouse is.

| Key or mouse action | Action |
| --- | --- |
| `s` | Create a state at the mouse |
| `i` | Create an initial state at the mouse |
| `t` | Draw a transition: click the border of the start state, click to add corners, then click the border of the target state |
| `Space` (while drawing) | Switch the direction of the transition's last corner |
| `Backspace` (while drawing) | Delete the last corner |
| `d` | Delete: click a state's header or a transition |
| `Escape` | Cancel drawing, redrawing or deleting |
| `Tab` | Show or hide the sidebar |
| `` ` `` | Show or hide the messages panel |
| `u`, `Ctrl+Z` | Undo |
| `r`, `Ctrl+Y` | Redo |
| Wheel, `Shift`+wheel | Scroll up and down, left and right |
| `Ctrl`+wheel | Zoom in and out |
| `Ctrl`+drag | Pan the drawing |
| Click a state's header or a transition | Select it |
| `Ctrl`+click a state's header | Select multiple states |
| Drag a state's header | Move the state with its substates |
| `Shift`+drag a state's header | Move the state without its substates |
| Drag a state's lower-right corner | Resize the state |
| Drag a transition's segment | Move the segment |
| Drag a transition's label | Move the label along the transition |
| Double-click a transition | Split the segment, so its parts can be moved apart |
| `Shift`+click a transition | Redraw it from the clicked segment |
| `Ctrl`+`Shift`+click a transition | Redraw the whole transition, keeping its label |
| `Alt`+click a transition | Normalize a straight transition: one vertex in the middle, the label centered |

While a transition is drawn, the wheel still zooms and scrolls, and moving the mouse to the edge of the drawing pans the view, so the transition can reach states that are out of view. While a transition is redrawn, the original stays visible, faded, until the new one is finished; `Escape` puts the original back.

### Messages panel

The panel at the bottom shows the results of code generation. It opens by itself when there is an error; otherwise its header counts the new messages. Drag its top edge to resize it.

If the text of a state or transition can't be processed, the message says what is wrong, and the location is highlighted in the drawing. Clicking the message shows it again.

## Project settings

Code generation starts from a file: the drawing itself, or a source file that belongs to it. zhsm looks for a `.chsm` folder in the folder of that file and in each of its parents, and uses:

1. the first `.chsm/<name>.json`, where `<name>` is the file's name without its extension (`main.json` for `main.c`), or, if there is none,
2. the first `.chsm/settings.json`.

The settings file maps file names to a drawing and a list of jobs:

``` json
{
    "main.c": {
        "drawing": "doc/main.html",
        "jobs": [
            {
                "title": "State machine function generator",
                "output": "main.c",
                "template": "main_sm.jinja",
                "template_params": {"prefix": "sm"},
                "insert": {
                    "start_mark": "State machine (generated code - do not edit)",
                    "end_mark": "End of generated code"
                },
                "dump_ir": true
            }
        ]
    }
}
```

All paths are relative to the folder of the file the settings are for (here, `main.c`).

| Setting | Meaning |
| --- | --- |
| `drawing` | The drawing of this file. It can be left out if the file is the drawing itself. |
| `jobs` | The code generation jobs, run in this order. |
| `title` | The job's name in the messages. Defaults to the template's name. |
| `output` | **Required.** The file to write. Its folder must exist. |
| `template` | **Required.** The Jinja template to render; see [Templates](#templates). |
| `template_params` | Any JSON object; templates read it as `data.template_params`. |
| `insert` | Instead of writing the whole `output` file, replace the lines between the first line that contains `start_mark` and the next line after it that contains `end_mark`. The file and both marks must exist. |
| `dump_ir` | `true` writes the [IR](ch3_ir_reference/ir_ref.md) next to the drawing, with the extension `.json`. |
| `raw_data` | `true` adds the drawing's raw data to the IR as `data.raw_data`. The `drawio.jinja` template needs it. |

Generated files keep the line endings of the file they replace.

## Templates

A job's template is looked up among the built-in templates first, then in the `.chsm` folder of the settings file. So don't give your own templates the names of the built-in ones:

| Built-in template | Output |
| --- | --- |
| `chsm_c_template.jinja`, `chsm_h_template.jinja` | C source and header for the [CRF](https://github.com/jszeman/chsm) framework |
| `chsm_c_swc_template.jinja`, `chsm_h_swc_template.jinja` | C source and header with `switch-case` states for the CRF framework |
| `drawio.jinja` | A [draw.io](https://www.drawio.com/) diagram of the drawing (needs `"raw_data": true`) |
| `chsm_template_snippets.jinja` | Not an output template: [snippets](../src/templates/chsm_template_snippets.jinja) to copy into your own templates |

Templates get the IR as `data`; [Chapter 3](ch3_ir_reference/ir_ref.md) describes it.

## Command line

```
zhsm
zhsm [serve] [--host HOST] [--port PORT] [--public DIR] [-s | --server-only]
```

Starts the editor; `zhsm` alone is the same as `zhsm serve`, and `serve` may be left out before the options. The editor listens on 127.0.0.1:27182 unless `--host` and `--port` say otherwise. `--public DIR` serves the editor's files from `DIR` instead of the built-in copy, which is useful when working on the editor itself.

zhsm opens the editor in Chrome's or Edge's app mode: a window of its own, without tabs or an address bar, with its own taskbar button. Without either browser, the editor opens in a tab of the default browser. The server keeps running in the console after the windows are closed; stop it with `Ctrl+C`. `-s` or `--server-only` opens no window; open the address in a browser yourself.

If a zhsm already serves on the port, starting another one only opens another editor window on it and exits, so each drawing can have a window of its own. With `--server-only` it reports the running zhsm and exits instead. If another program has the port, zhsm says so and exits; use `--port` to choose another one.

```
zhsm gen [--dump-ir] FILE...
```

Runs the code generation jobs of each `FILE` (a drawing, or a source file named in the settings), like the `Code gen` button, and prints one line per job: `OK`, `FAILED` with the reason, or `ERROR` if the settings or the drawing can't be processed. The exit code is 1 if anything failed. `--dump-ir` writes the IR for every job, as if each had `"dump_ir": true`.

```
zhsm -c [-d] FILE...
```

The same as `gen`, with the options of the old Python generator (`chsm_backend.py -c`; `-d` dumps the IR).
