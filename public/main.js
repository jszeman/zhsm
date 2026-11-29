import { Gui } from './modules/gui.mjs';
import { Model } from './modules/model.js';
import { Terminal } from './modules/terminal.mjs';
import { state_machine } from './data.js';

// One indentation step in the sidebar's Text area.
const INDENT = '    ';
const INDENT_PREFIX = /^ {1,4}/;
const THEME_KEY = 'zhsm.theme'; // also read by the script in index.html


class App {
	constructor(model)
	{
		this.model = new Model(state_machine);
		this.gui = new Gui();
		this.drawing = null;
		this.drag_data = {};
		this.resize_data = {};
		this.tr_draw_data = {};
		this.mouse_pos = [0, 0];
		this.enable_keys = true;
		this.text_state_id = '';
		this.text_tr_id = '';
		this.busy = false;
		this.prop_editor = {
			obj_id: null,
			obj_type: null
		};
		this.file_name = '';
		this.filepath = null;
		// The drawing object the last code generation error is about.
		this.error_location = null;
		
		this.model.states().map(s => this.render_state(s), this);
		this.model.transitions().map(t => this.render_transiton(t), this);

		this.body = document.querySelector('body');
		this.main = document.querySelector('main');

		this.title = document.querySelector('#title');
		this.terminal = new Terminal(document.querySelector('#terminal'));
		
		this.body.addEventListener("keydown", event => {
			if (!this.enable_keys) return;
			if (event.isComposing || event.keyCode === 229) {
				return;
			}
			this.dispatch('KEYDOWN', event);
		});

		this.title_input = document.querySelector('#obj-label');
		this.title_input.addEventListener('focus', e => this.dispatch('LABEL_FOCUS', e));
		this.title_input.addEventListener('blur', e => this.field_blur('LABEL_BLUR', e));
		// Enter (or Ctrl+Enter) applies the title or label, like the Apply button.
		this.title_input.addEventListener('keydown', e => {
			if ((e.key === 'Enter') && !e.isComposing)
			{
				e.preventDefault();
				e.stopPropagation();
				this.dispatch('APPLY_TITLE', e);
			}
		});

		this.text_area = document.querySelector('#obj-text');
		this.text_area.addEventListener('focus', e => this.dispatch('TEXT_FOCUS', e));
		this.text_area.addEventListener('blur', e => this.field_blur('TEXT_BLUR', e));
		this.text_area.addEventListener('keydown', e => this.text_area_keydown(e));

		// Clicking the drawing ends editing in the sidebar. The drawing's own
		// mousedown handlers call preventDefault, which keeps the focus where
		// it is, so without this the keys would still go to the field (e.g.
		// after applying with Enter or Ctrl+Enter).
		this.main.addEventListener('mousedown', () => {
			const active = document.activeElement;
			if ((active === this.title_input) || (active === this.text_area)) active.blur();
		}, true);

		this.sidebar = document.querySelector('#sidebar');

		this.sidebar_handle = document.querySelector('#sidebar-handle');
		this.sidebar_handle.addEventListener('mousedown', e => this.dispatch('SB_HANDLE_MDOWN', e));

		this.sidebar_handle_text = document.querySelector('#sidebar-handle-text');
		this.sidebar_handle_text.addEventListener('click', e => this.dispatch('SB_HANDLE_TEXT_CLICK', e));
		this.sidebar_handle_text.addEventListener('mousedown', e => this.dispatch('SB_HANDLE_TEXT_MDOWN', e));

		this.title_reset_btn = document.querySelector('#btn-label-reset');
		this.title_reset_btn.addEventListener('click', e => this.dispatch('RESET_TITLE', e));

		this.text_reset_btn = document.querySelector('#btn-text-reset');
		this.text_reset_btn.addEventListener('click', e => this.dispatch('RESET_TEXT', e));

		this.title_apply_btn = document.querySelector('#btn-label-apply');
		this.title_apply_btn.addEventListener('click', e => this.dispatch('APPLY_TITLE', e));

		this.text_apply_btn = document.querySelector('#btn-text-apply');
		this.text_apply_btn.addEventListener('click', e => this.dispatch('APPLY_TEXT', e));

		this.save_btn = document.querySelector('#btn-save');
		this.save_btn.addEventListener('click', e => this.dispatch('SAVE', e));

		this.open_btn = document.querySelector('#btn-open');
		this.open_btn.addEventListener('click', e => this.dispatch('OPEN', e));

		this.codegen_btn = document.querySelector('#btn-codegen');
		this.codegen_btn.addEventListener('click', e => this.dispatch('CODE_GEN', e));

		this.fit_btn = document.querySelector('#btn-fit');
		this.fit_btn.addEventListener('click', () => this.gui.fit_all());

		// The version under the help table; it stays "zhsm" if unknown.
		fetch('/api/version')
			.then(res => res.ok ? res.json() : null)
			.then(info => {
				if (info && info.version)
					document.querySelector('#version').textContent = `zhsm ${info.version}`;
			})
			.catch(() => {});

		// Light or dark: the page head sets the saved choice or the system
		// setting; the button switches and remembers it. Until a choice is
		// saved, the theme follows the system setting.
		this.theme_btn = document.querySelector('#btn-theme');
		this.theme_btn.addEventListener('click', () => {
			const theme = (document.documentElement.dataset.theme === 'dark') ? 'light' : 'dark';
			document.documentElement.dataset.theme = theme;
			localStorage.setItem(THEME_KEY, theme);
		});
		matchMedia('(prefers-color-scheme: dark)').addEventListener('change', e => {
			if (!localStorage.getItem(THEME_KEY))
			{
				document.documentElement.dataset.theme = e.matches ? 'dark' : 'light';
			}
		});

		this.body.addEventListener('mousemove', event => {
			this.mouse_client = [event.clientX, event.clientY];
			this.mouse_pos = this.gui.get_absolute_pos(event);
			this.dispatch('MOUSEMOVE', event);
			this.edge_pan();
		});
		// The pointer left the page: don't keep panning toward where it was.
		document.documentElement.addEventListener('mouseleave', () => { this.mouse_client = null; });
		this.edge_pan_frame = null;

		this.body.addEventListener('mouseup', event => {
			this.dispatch('MOUSEUP', event);
		});

		this.gui.svg.addEventListener('click', event => {
			this.dispatch('CLICK', event);
		});

		this.gui.svg.addEventListener('wheel', event => {
			if (event.ctrlKey)
			{
				this.dispatch('DRAWING_CTRL_WHEEL', event);
			}
			else if (event.shiftKey)
			{
				this.dispatch('DRAWING_SHIFT_WHEEL', event);
			}
			else
			{
				this.dispatch('DRAWING_WHEEL', event);
			}
		});

		this.gui.svg.addEventListener('mousedown', event => {
			if (event.ctrlKey)
			{
				this.dispatch('DRAWING_CTRL_MDOWN', event);
			}
			else
			{
				this.dispatch('DRAWING_MDOWN', event);
			}
		});

		this.state = this.idle_state;
	}

	load_model(data)
	{
		this.gui.clear();
		this.error_location = null;

		const backend_data = JSON.parse(data);
		this.model = new Model(backend_data.drawing);
		this.model.states().map(s => this.render_state(s), this);
		this.model.transitions().map(t => this.render_transiton(t), this);

		this.gui.set_view(this.model.get_view());

		this.set_file(backend_data);
		
		this.prop_editor = {
			obj_id: null,
			obj_type: null
		};
	}

	// Show the opened file's name, with its full path (and the drawing's,
	// when that is another file) in the name's tooltip. `file` is the
	// server's {path, fname, drawing_path}.
	set_file(file)
	{
		this.filepath = file.path;
		this.file_name = file.fname;
		this.title.textContent = this.file_name;
		document.title = this.file_name;
		let tip = file.path || '';
		if (file.path && file.drawing_path && file.drawing_path !== file.path)
			tip += `
drawing: ${file.drawing_path}`;
		this.title.title = tip;
	}

	changed()
	{
		return this.model.changed;
	}

	push_transition_changes_to_gui()
	{
		this.model.changes.trans_new.map(d => this.render_transiton(...d), this);

		this.model.changes.trans_redraw.map(d =>
			{
				const [tr_id, tr] = d;
				this.gui.redraw_path_with_arrow(tr_id, tr.vertices, tr.label, tr.label_pos);
			}, this);

		this.model.changes.trans_set_label.map(d => this.gui.paths[d[0]].set_label(this.model.chop_text(d[1].label)), this);

		this.model.changes.trans_del.map(d => this.gui.delete_transition(d[0]), this);

		this.model.changes.trans_set_label_pos.map(d => this.gui.paths[d[0]].set_label_pos(d[1]), this);
	}

	push_state_changes_to_gui()
	{
		this.model.changes.state_new.map(d => this.render_state(...d), this);
		this.model.changes.state_del.map(d => this.gui.delete_state(d[0]), this);
		this.model.changes.state_move.map(d => this.gui.states[d[0]].move(d[1].pos), this);
		this.model.changes.state_resize.map(d => this.gui.states[d[0]].resize(d[1].size), this);
		this.model.changes.state_set_text.map(d => this.gui.states[d[0]].set_text(d[1].text.map(this.model.chop_text, this.model),), this);
		this.model.changes.state_set_title.map(d => this.gui.states[d[0]].set_title(d[1].title), this);
	}

	push_model_changes_to_gui()
	{
		this.push_transition_changes_to_gui();
		this.push_state_changes_to_gui();

		this.model.ack_changes();
	}

	// While a transition is drawn, pan the view when the pointer is near an
	// edge of the drawing (or past it), so the transition can reach parts
	// that are out of view. The closer to the edge, the faster it pans. Runs
	// once per animation frame for as long as the pointer stays there.
	edge_pan()
	{
		if (this.edge_pan_frame !== null) return; // already running
		const EDGE = 30;     // pixels from the edge where panning starts
		const MAX_SPEED = 12; // pixels per frame at the edge

		const step = () => {
			this.edge_pan_frame = null;
			if (this.state !== this.transition_drawing_state || !this.mouse_client) return;

			const [x, y] = this.mouse_client;
			const view = this.gui.svg.getBoundingClientRect();
			const speed = dist => (dist < EDGE) ? MAX_SPEED * Math.min(1, (EDGE - dist) / EDGE) : 0;
			const dx = speed(x - view.left) - speed(view.right - x);
			const dy = speed(y - view.top) - speed(view.bottom - y);
			if (dx === 0 && dy === 0) return;

			this.gui.pan_by(dx, dy);
			this.mouse_pos = this.gui.get_absolute_pos({ clientX: x, clientY: y });
			this.dispatch('MOUSEMOVE', null);
			this.edge_pan_frame = requestAnimationFrame(step);
		};
		this.edge_pan_frame = requestAnimationFrame(step);
	}

	dispatch(event, data)
	{
		const start_state = this.state;

		try
		{
			this.state(event, data);

			this.push_model_changes_to_gui();
		}
		catch (e)
		{
			// Without this, the pending changes that failed would fail again
			// on every later event and the editor would stop responding.
			this.recover_from_error(e);
			return;
		}

		if ((this.state === this.idle_state) && (this.state !== start_state))
		{
			this.save_state();
		}
	}

	// An editor action failed: report it, drop the pending changes, end
	// whatever was in progress and draw everything again from the model.
	recover_from_error(e)
	{
		console.error(e);
		this.terminal.error(`Editor error: ${e.message}. The drawing was redrawn; check the last change, and use Undo if it looks wrong.`);

		this.model.ack_changes();
		this.tr_draw_data = {};
		this.drag_data = {};
		this.resize_data = {};
		this.gui.set_cursor('auto');
		this.state = this.idle_state;

		try
		{
			this.model.repair_connectors();
			this.gui.clear();
			this.gui.set_view(this.model.get_view());
			this.model.states().map(s => this.render_state(s), this);
			this.model.transitions().map(t => this.render_transiton(t), this);
		}
		catch (e2)
		{
			console.error(e2);
			this.terminal.error(`Could not redraw the drawing: ${e2.message}`);
		}
	}

	undo()
	{
		const view = this.model.undo();
		this.gui.clear();
		
		if (view !== null)
		{
			this.gui.set_view(view);
		}

		this.model.states().map(s => this.render_state(s), this);
		this.model.transitions().map(t => this.render_transiton(t), this);
	}

	redo()
	{
		const view = this.model.redo();
		this.gui.clear();

		if (view !== null)
		{
			this.gui.set_view(view);
		}

		this.model.states().map(s => this.render_state(s), this);
		this.model.transitions().map(t => this.render_transiton(t), this);
	}

	save_state()
	{
		// The drawing changed: the error marks may no longer be right.
		this.clear_error_location();
		if (this.model.save_state(this.gui.get_view()))
		{
			this.title.textContent = '*' + this.file_name;
		}
	}

	idle_state(event, data)
	{
		//console.log('idle', event);
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'KeyS':
						this.create_state(this.mouse_pos);
						this.save_state();
						break;

					case 'KeyI':
						this.create_initial_state(this.mouse_pos);
						this.save_state();
						break;

					case 'KeyT':
						this.tr_draw_data = {}; // a new transition, not a redraw
						this.start_transition();
						this.state = this.select_tr_start_state;
						break;

					case 'Tab':
						data.preventDefault();
						this.toggle_sidebar();
						break;

					case 'Backquote':
						data.preventDefault();
						this.terminal.toggle();
						break;
						
					case 'KeyD':
						this.clear_sidebar();
						this.start_delete_state_or_transition();
                        this.state = this.delete_st_or_tr_state;
						this.model.transitions().map(t => this.gui.redraw_path_change_line_color(t, true));
						break;

					case 'KeyZ':
						if (data.ctrlKey)
						{
							this.undo();
						}
						break;

					case 'KeyY':
						if (data.ctrlKey)
						{
							this.redo();
						}
						break;
	

					case 'KeyU':
						this.undo();
						break;

					case 'KeyR':
						this.redo();
						break;
				}
				break;

			case 'MOUSEMOVE':
				//console.log('idle', 'MOUSE_MOVE', data);
				break;

			case 'RESET_TITLE':
				this.reset_title();
				break

			case 'RESET_TEXT':
				this.reset_text();
				break;

			case 'APPLY_TITLE':
				this.apply_title();
				this.save_state();
				break;

			case 'APPLY_TEXT':
				this.apply_text();
				this.save_state();
				break;

			case 'LABEL_FOCUS':
			case 'TEXT_FOCUS':
				this.highlight_object();
				this.enable_keys = false;
				break;

			case 'LABEL_BLUR':
			case 'TEXT_BLUR':
				this.enable_keys = true;
				break;

			case 'STATE_HEADER_M_DOWN':
				this.state_drag_start(data.event, data.id, true);
				this.state = this.state_dragging_state;
				break;

			case 'STATE_HEADER_SHIFT_M_DOWN':
				this.state_drag_start(data.event, data.id, false);
				this.state = this.state_dragging_state;
				break;

			case 'STATE_RESIZE':
				this.state_resize_start(data.event, data.id);
				this.state = this.state_resizing_state;
				break;

			case 'TR_M_DOWN':
				this.trans_drag_start(data.event, data.id);
				this.state = this.transition_dragging_state;
				break;

			case 'TR_LABEL_M_DOWN':
				this.trans_label_drag_start(data.event, data.id);
				this.state = this.transition_label_dragging_state;
				break;

			case 'TR_DBLCLICK':
				this.trans_split(data.event, data.id);
				this.save_state();
				break;

			case 'TXT_CLICK':
				this.dim_object();
				this.cache_text_changes();
				this.prop_editor.obj_id = data.event.target.firstChild.textContent;
				this.prop_editor.obj_type = 'text';
				this.show_obj_text();
				break;

			case 'TR_CLICK':
				data.event.stopPropagation();
				this.dim_object();
				this.drop_selection();
				this.cache_text_changes();
				this.prop_editor.obj_id = data.id;
				this.prop_editor.obj_type = 'transition';
				this.highlight_object();
				this.show_obj_text();
				break;

			case 'STATE_HEADER_CLICK':
				data.event.stopPropagation();
				if (!this.model.selection.has(data.id))
				{
					this.dim_object();
				}
				this.drop_selection();
				this.cache_text_changes();
				this.prop_editor.obj_id = data.id;
				this.prop_editor.obj_type = 'state';
				this.highlight_object();
				this.show_obj_text();
				break;

			case 'STATE_HEADER_CTRL_CLICK':
				data.event.stopPropagation();
				this.dim_object();
				this.select_state(data.id);
				break;

			case 'TR_SHIFT_CLICK':
				{
					const p = this.gui.get_absolute_pos(data.event);
					// Escape puts the transition back as it was.
					this.tr_draw_data.snapshot = this.model.transition_snapshot(data.id);
					// A faded copy of the whole transition stays until the
					// redraw is done; the transition itself is the one drawn.
					// The copy is taken before the path changes.
					this.gui.paths[data.id].show_ghost();
					this.gui.paths[data.id].show_original();
					if (!this.model.transition_restart_from_pos(data.id, p))
					{
						// No segment at the click: nothing to redraw.
						this.gui.paths[data.id].remove_ghost();
						this.tr_draw_data = {};
						break;
					}
					this.start_transition();
					this.gui.paths[data.id].add_handle_class('transition_handle_highlight_draw');
					this.tr_draw_data.trans_id = data.id;
					this.state = this.transition_drawing_state;
				}
				break;

			case 'TR_ALT_CLICK':
				// Normalize a straight transition: one vertex in the middle,
				// the label centered there.
				data.event.stopPropagation();
				if (this.model.normalize_transition(data.id, this.gui.paths[data.id].get_label_box()))
				{
					this.save_state();
				}
				else
				{
					this.terminal.warn('Only a straight transition can be normalized.');
				}
				break;

			case 'TR_CTRL_SHIFT_CLICK':
				// Redraw the whole transition: pick a new start on a state
				// border, then draw it like a new one. It keeps its label.
				data.event.stopPropagation();
				this.dim_object();
				this.drop_selection();
				this.tr_draw_data.trans_id = data.id;
				this.tr_draw_data.snapshot = this.model.transition_snapshot(data.id);
				this.gui.paths[data.id].add_handle_class('transition_handle_highlight_draw');
				this.gui.paths[data.id].show_ghost();
				this.start_transition();
				this.state = this.select_tr_start_state;
				break;

			case 'CLICK':
				this.dim_object();
				this.drop_selection();
				this.cache_text_changes();
				break;

			case 'SB_HANDLE_MDOWN':
				data.stopPropagation();
				this.state = this.sidebar_resizing_state;
				break;

			case 'SB_HANDLE_TEXT_MDOWN':
				data.stopPropagation();
				break;

			case 'SB_HANDLE_TEXT_CLICK':
				data.stopPropagation();
				data.preventDefault();
				this.toggle_sidebar();
				break;

			case 'DRAWING_CTRL_WHEEL':
			case 'DRAWING_WHEEL':
			case 'DRAWING_SHIFT_WHEEL':
				this.view_wheel(event, data);
				break;

			case 'DRAWING_CTRL_MDOWN':
				this.state_drag_start(data, '__top__', true);
				this.state = this.state_dragging_state;
				break;

			case 'SAVE':
				this.save_and_generate(false);
				break;

			case 'OPEN':
				this.busy = true;
				this.backend_open_file();
				this.busy = false;
				break;

			case 'CODE_GEN':
				this.save_and_generate(true);
				break;

			case 'CODEGEN_RESULT':
				console.log(data);
				break;
		}
	}

	async backend_open_file()
	{
		try {
			const res = await fetch('/api/pick-file');

			if (res.status === 204) {
				return; // The dialog was canceled.
			}
			if (!res.ok) {
				const msg = await res.text();
				this.terminal.error(`Cannot open the file: ${msg || `${res.status} ${res.statusText}`}`);
				return;
			}

			const text = await res.text();
			this.load_model(text);
			const opened = JSON.parse(text);
			if (opened.drawing_path && opened.drawing_path !== opened.path) {
				this.terminal.info(`Opened ${opened.path}\n  drawing: ${opened.drawing_path}`);
			} else {
				this.terminal.info(`Opened ${opened.path}`);
			}
		} catch (err) {
			this.terminal.error(`Open request failed: ${err}`);
		}
	}

	async backend_genereate_code()
	{
		// Send the drawing itself (the model's data), not the Model object.
		const o = {
			data: this.model.data,
			path: this.filepath
		};

		this.terminal.info(`Generating code for ${this.filepath}`);
		try {
			const res = await fetch('/api/codegen', {
				method: 'POST',
				headers: { 'Content-Type': 'application/json' },
				body: JSON.stringify(o),
			});

			// A report as JSON, or plain text for a malformed request.
			if (!(res.headers.get('content-type') || '').startsWith('application/json')) {
				const msg = await res.text();
				this.terminal.error(`Code generation failed: ${msg || `${res.status} ${res.statusText}`}`);
				return false;
			}

			const report = await res.json();
			if (report.error) {
				const location = report.location;
				if (location) {
					this.show_error_location(location);
					this.terminal.error(`Code generation failed: ${report.error}`,
						() => this.show_error_location(location));
				} else {
					this.terminal.error(`Code generation failed: ${report.error}`);
				}
			}
			for (const job of report.jobs) {
				if (job.ok) {
					this.terminal.ok(`OK      ${job.title}: ${job.output}`);
				} else {
					this.terminal.error(`FAILED  ${job.title}: ${job.error}`);
				}
			}
			if (report.ok) {
				const n = report.jobs.length;
				this.terminal.ok(`Code generation done, ${n} job${n === 1 ? '' : 's'}.`);
			}
			return report.ok;
		} catch (err) {
			this.terminal.error(`Code generation request failed: ${err}`);
			return false;
		}
	}

	
	// Save the drawing, then generate the code if asked. Generation uses
	// the same drawing that was just saved, and is skipped if saving
	// failed or was canceled.
	async save_and_generate(generate)
	{
		if (this.busy) return;
		this.busy = true;
		try {
			// Before saving: the marks must not end up in the saved page.
			this.clear_error_location();
			this.model.set_view(this.gui.get_view());
			const saved = await this.backend_save_state_machine(this.main.innerHTML, this.model.get_data_string(), this.filepath);
			if (saved && generate) {
				await this.backend_genereate_code();
			}
		} finally {
			this.busy = false;
		}
	}

	// Returns true if the drawing was saved. Without a file path the
	// server asks where to save it.
	async backend_save_state_machine(inner_html, data_str, filepath)
	{
		try {
			const res = await fetch('/api/save', {
				method: 'POST',
				headers: { 'Content-Type': 'application/json' },
				body: JSON.stringify({ path: filepath, svg: inner_html, json: data_str }),
			});

			if (res.status === 204) {
				this.terminal.warn('Save canceled.');
				return false;
			}
			if (!res.ok) {
				const msg = await res.text();
				this.terminal.error(`Cannot save the drawing: ${msg || `${res.status} ${res.statusText}`}`);
				return false;
			}

			const result = await res.json();
			this.terminal.ok(`Saved drawing in ${result.drawing_path}`);
			this.set_file(result);
			this.model.clr_changed();
			return true;
		} catch (err) {
			this.terminal.error(`Save request failed: ${err}`);
			return false;
		}
	}

	// Mark the state or transition a code generation error is about
	// ({kind, id, row, col} from the server), bring it into view and
	// select it, so its text can be fixed right away.
	show_error_location(location)
	{
		this.clear_error_location();

		const {kind, id, row} = location;
		const obj = kind === 'state' ? this.gui.states[id] : this.gui.paths[id];
		if (!obj) return; // Deleted since.

		obj.mark_error(row);
		this.error_location = location;
		this.gui.reveal(id);

		if (this.state === this.idle_state)
		{
			this.dim_object();
			this.drop_selection();
			this.cache_text_changes();
			this.prop_editor.obj_id = id;
			this.prop_editor.obj_type = kind;
			this.highlight_object();
			this.show_obj_text();
		}
	}

	clear_error_location()
	{
		if (!this.error_location) return;

		const {kind, id} = this.error_location;
		const obj = kind === 'state' ? this.gui.states[id] : this.gui.paths[id];
		if (obj) obj.clear_error();
		this.error_location = null;
	}

	// Editing keys of the sidebar's Text area:
	//   Tab        insert 4 spaces; with several lines selected, indent them
	//   Shift+Tab  remove up to 4 leading spaces from the current line(s)
	//   Enter      start the new line with the current line's indentation,
	//              one level deeper after a line ending with '{'
	//   }          on a line with only spaces, remove one level first
	//   Ctrl+Enter apply the text
	// A sidebar field lost the focus: the drawing's keys work again, whatever
	// state the editor is in (only the idle state handles the BLUR events).
	field_blur(event, e)
	{
		this.enable_keys = true;
		this.dispatch(event, e);
	}

	text_area_keydown(e)
	{
		if (e.isComposing) return;

		// Ctrl+Enter applies the text, like the Apply button.
		if ((e.key === 'Enter') && e.ctrlKey && !e.altKey && !e.metaKey)
		{
			e.preventDefault();
			e.stopPropagation();
			this.dispatch('APPLY_TEXT', e);
			return;
		}

		const ta = this.text_area;
		const v = ta.value;
		const [start, end] = [ta.selectionStart, ta.selectionEnd];
		const line_start = v.lastIndexOf('\n', start - 1) + 1;
		let line_end = v.indexOf('\n', start);
		if (line_end < 0) line_end = v.length;

		// '}' on an otherwise empty line closes a block: one level less.
		// Checked before the modifiers, because on many keyboards '}' is
		// typed with AltGr, which the browser reports as Ctrl+Alt.
		if ((e.key === '}') && !e.metaKey && (start === end))
		{
			const before = v.slice(line_start, start);
			const after = v.slice(start, line_end);
			if (/^ +$/.test(before) && /^ *$/.test(after))
			{
				e.preventDefault();
				this.text_area_replace(line_start, start, before.replace(INDENT_PREFIX, '') + '}');
				return;
			}
		}

		if (e.ctrlKey || e.altKey || e.metaKey) return;

		if (e.key === 'Tab')
		{
			e.preventDefault(); // not to the next control
			e.stopPropagation(); // not the sidebar toggle

			const multi_line = v.slice(start, end).includes('\n');
			if (!e.shiftKey && !multi_line)
			{
				this.text_area_replace(start, end, INDENT);
				return;
			}

			// The whole lines touched by the selection. A selection ending
			// right after a newline does not include the next line.
			const last = ((end > start) && (v[end - 1] === '\n')) ? end - 1 : end;
			let sel_end = v.indexOf('\n', last);
			if (sel_end < 0) sel_end = v.length;

			const lines = v.slice(line_start, sel_end).split('\n');
			const changed = e.shiftKey
				? lines.map(l => l.replace(INDENT_PREFIX, ''))
				: lines.map(l => (l.length > 0) ? INDENT + l : l);

			this.text_area_replace(line_start, sel_end, changed.join('\n'));

			// Keep the selection on the same text.
			const first_delta = changed[0].length - lines[0].length;
			const total_delta = changed.join('\n').length - (sel_end - line_start);
			const new_start = Math.max(line_start, start + first_delta);
			const new_end = (end > start) ? Math.max(new_start, end + total_delta) : new_start;
			ta.setSelectionRange(new_start, new_end);
		}
		else if ((e.key === 'Enter') && !e.shiftKey)
		{
			const before = v.slice(line_start, start);
			const indent = before.match(/^ */)[0];
			if (!/\{ *$/.test(before))
			{
				if (indent.length === 0) return; // the default newline

				e.preventDefault();
				e.stopPropagation();
				this.text_area_replace(start, end, '\n' + indent);
				return;
			}

			// After '{': the new line is one level deeper. Right before a
			// '}', as in "{|}", the '}' moves to a line of its own.
			e.preventDefault();
			e.stopPropagation();
			const closes = /^ *\}/.test(v.slice(end, line_end));
			this.text_area_replace(start, end, '\n' + indent + INDENT + (closes ? '\n' + indent : ''));
			if (closes)
			{
				const cursor = start + 1 + indent.length + INDENT.length;
				ta.setSelectionRange(cursor, cursor);
			}
		}
	}

	// Replace v[start, end) of the Text area with `text`, keeping the
	// browser's undo (Ctrl+Z) working where it supports it.
	text_area_replace(start, end, text)
	{
		const ta = this.text_area;
		ta.setSelectionRange(start, end);
		const done = (text.length > 0)
			? document.execCommand('insertText', false, text)
			: ((start === end) || document.execCommand('delete'));
		if (!done)
		{
			ta.setRangeText(text, start, end, 'end');
		}
	}

	clear_sidebar()
	{
		this.dim_object();
		this.cache_text_changes();
		this.clear_text_inputs();
		this.prop_editor.obj_id = null;
		this.prop_editor.obj_type = null;
	}

	toggle_sidebar()
	{
		this.sidebar.hidden = !this.sidebar.hidden;
		this.sidebar_handle_text.textContent = this.sidebar.hidden ? '>' : '<';
	}

	sidebar_resizing_state(event, data)
	{
		//console.log('resize', event);
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;

			case 'MOUSEMOVE':
				data.preventDefault();
				data.stopPropagation();
				if (!this.sidebar.hidden)
				{
					this.sidebar.style.flex = `0 0 ${(data.x - this.sidebar.getBoundingClientRect().left - 10)}px`;
				}
				break

			case 'MOUSEUP':
				this.gui.set_cursor('auto');
				this.state = this.idle_state;
				break;
		}
	}

	highlight_state(state_id)
	{
		this.gui.states[state_id].add_border_class('state_border_highlight');
	}

	dim_state(state_id)
	{
		this.gui.states[state_id].remove_border_class('state_border_highlight');
	}

	drop_selection()
	{
		for (let state_id of this.model.selection)
		{
			this.dim_state(state_id);
		}
		this.model.drop_selection();
	}

	select_state(state_id)
	{
		for (let state_id of this.model.selection)
		{
			this.dim_state(state_id);
		}

		this.model.select_state(state_id);

		for (let state_id of this.model.selection)
		{
			this.highlight_state(state_id);
		}
	}

	highlight_object()
	{
		const {obj_id, obj_type} = this.prop_editor;

		if (obj_type === 'state')
		{
			this.highlight_state(obj_id);
			this.sidebar.classList.add('sidebar-selected');
		}
		else if (obj_type === 'transition')
		{
			this.gui.paths[obj_id].add_handle_class('transition_handle_highlight_edit');
			this.sidebar.classList.add('sidebar-selected');
		}
	}

	dim_object()
	{
		const {obj_id, obj_type} = this.prop_editor;

		if ((obj_type === 'state') && (obj_id in this.gui.states))
		{
			this.dim_state(obj_id);
		}
		else if ((obj_type === 'transition') && (obj_id in this.gui.paths))
		{
			this.gui.paths[obj_id].remove_handle_class('transition_handle_highlight_edit');
		}
		
		this.sidebar.classList.remove('sidebar-selected');
	}

	reset_title()
	{
		const {obj_id, obj_type} = this.prop_editor;

		if (obj_type === 'state')
		{
			const text = this.model.reset_state_title(obj_id);
			this.title_input.value = text.title;
		}
		else if (obj_type === 'transition')
		{
			this.title_input.value = this.model.reset_transition_label(obj_id);
		}
	}

	apply_title()
	{
		const {obj_id, obj_type} = this.prop_editor;

		switch (obj_type)
		{
			case 'state':
				this.model.apply_state_title(obj_id, this.title_input.value);
				break;

			case 'transition':
				this.model.apply_transition_label(obj_id, this.title_input.value);
				break;
		}
	}

	reset_text()
	{
		const {obj_id, obj_type} = this.prop_editor;

		if (obj_type === 'state')
		{
			const text = this.model.reset_state_text(obj_id);
			this.text_area.value = text.text;
		}
	}

	apply_text()
	{
		const {obj_id, obj_type} = this.prop_editor;

		switch (obj_type)
		{
			case 'state':
				this.model.apply_state_text(obj_id, this.text_area.value);
				break;
		}
	}

	cache_text_changes()
	{
		const {obj_id, obj_type} = this.prop_editor;

		switch (obj_type)
		{
			case 'state':
				const state_text = {title: this.title_input.value, text: this.text_area.value};
				this.model.cache_state_text(obj_id, state_text);
				break;

			case 'transition':
				this.model.cache_transition_label(obj_id, this.title_input.value);
				break;

			case 'text':
				this.model.cache_note_text(obj_id, this.text_area.value);
				break;
		}
	}

	show_state_text(state_id)
	{
		const text = this.model.get_state_text(state_id);

		this.title_input.disabled = false;
		this.title_input.value = text.title;
		this.text_area.disabled = false;
		this.text_area.value = text.text;
	}

	show_transition_text(tr_id)
	{
		this.title_input.disabled = false;
		this.title_input.value = this.model.get_transition_text(tr_id);
		this.text_area.value = '';
		this.text_area.disabled = true;
	}

	show_note_text(obj_id)
	{
		this.title_input.disabled = true;
		this.title_input.value = obj_id;
		this.text_area.disabled = false;
		this.text_area.value = this.model.get_note_text(obj_id);
	}

	clear_text_inputs()
	{
		this.title_input.disabled = false;
		this.title_input.value = '';
		this.text_area.disabled = false;
		this.text_area.value = '';
	}

	show_obj_text()
	{
		const {obj_id, obj_type} = this.prop_editor;

		switch (obj_type)
		{
			case 'state':
				this.show_state_text(obj_id);
				break;

			case 'transition':
				this.show_transition_text(obj_id);
				break;

			case 'text':
				this.show_note_text(obj_id);
				break;
		}
	}

	start_transition()
	{
		this.gui.set_cursor('crosshair');
	}
	
	start_delete_state_or_transition()
	{
		this.gui.set_cursor('crosshair');
	}

	// Ctrl+wheel zooms at the pointer, the wheel scrolls up and down and
	// Shift+wheel left and right. Used in every state where the view may
	// move: idle and while a transition is started or drawn.
	view_wheel(event, data)
	{
		data.stopPropagation();
		data.preventDefault();
		switch(event)
		{
			case 'DRAWING_CTRL_WHEEL':
				{
					const p = this.gui.get_absolute_pos(data);
					if (data.deltaY < 0)
					{
						this.gui.zoom_in(p);
					}
					else
					{
						this.gui.zoom_out(p);
					}
				}
				break;

			case 'DRAWING_WHEEL':
				if (data.deltaY < 0)
				{
					this.gui.pan_up();
				}
				else
				{
					this.gui.pan_down();
				}
				break;

			case 'DRAWING_SHIFT_WHEEL':
				if (data.deltaY < 0)
				{
					this.gui.pan_right();
				}
				else
				{
					this.gui.pan_left();
				}
				break;
		}
		// The pointer now points at another place in the drawing.
		this.mouse_pos = this.gui.get_absolute_pos(data);
	}

	select_tr_start_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						if (this.tr_draw_data.snapshot)
						{
							// Ctrl+Shift+Click redraw canceled: nothing changed yet.
							this.gui.paths[this.tr_draw_data.trans_id].remove_handle_class('transition_handle_highlight_draw');
							this.gui.paths[this.tr_draw_data.trans_id].remove_ghost();
							this.tr_draw_data = {};
						}
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;

			case 'DRAWING_CTRL_WHEEL':
			case 'DRAWING_WHEEL':
			case 'DRAWING_SHIFT_WHEEL':
				this.view_wheel(event, data);
				break;

			case 'STATE_BORDER_CLICK':
				data.event.stopPropagation();
				const pos = this.gui.get_state_rel_pos(data.event, data.id);
				if (this.tr_draw_data.snapshot)
				{
					// Redrawing an existing transition from a new start.
					if (this.model.transition_restart_from_state(this.tr_draw_data.trans_id, data.id, pos))
					{
						// The transition is being drawn now; its faded copy
						// stays until the new one is done.
						this.gui.paths[this.tr_draw_data.trans_id].show_original();
						this.state = this.transition_drawing_state;
					}
					break;
				}
				const tr_id = this.model.set_transition_start(data.id, pos);
				if (tr_id !== '')
				{
					this.tr_draw_data.trans_id = tr_id;
					this.render_transiton(tr_id);
					this.state = this.transition_drawing_state;
					this.gui.paths[tr_id].add_handle_class('transition_handle_highlight_draw');
				}
				break;
		}
	}
	
	delete_st_or_tr_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.leave_delete_state();
						break;
				}
				break;
			
			case 'TR_M_DOWN':								//deleting a transition
				this.model.delete_transition(data.id);
				this.leave_delete_state();
				break;

			case 'STATE_HEADER_M_DOWN':							//deleting a state
				this.model.delete_state(data.id);
				this.leave_delete_state();
				break;

			case 'STATE_HEADER_M_OVER':
				this.gui.states[data.id].add_border_class('state_border_deleting');
				break;

			case 'STATE_HEADER_M_LEAVE':
				this.gui.states[data.id].remove_border_class('state_border_deleting');
				break;
		}
	}

	leave_delete_state()
	{
		this.gui.set_cursor('auto');
		this.state = this.idle_state;
		this.model.transitions().map(t => this.gui.redraw_path_change_line_color(t, false));
	}

	transition_drawing_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						if (this.tr_draw_data.snapshot)
						{
							// A redraw: put the transition back as it was.
							this.model.transition_restore(this.tr_draw_data.trans_id, this.tr_draw_data.snapshot);
							this.gui.paths[this.tr_draw_data.trans_id].remove_handle_class('transition_handle_highlight_draw');
							this.gui.paths[this.tr_draw_data.trans_id].remove_ghost();
						}
						else
						{
							this.model.delete_transition(this.tr_draw_data.trans_id);
						}
						this.tr_draw_data = {};
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;

					case 'Space':
						this.model.switch_transition_elbow(this.tr_draw_data.trans_id, this.mouse_pos);
						break;

					case 'Backspace':
						data.preventDefault();
						this.model.remove_transition_vertex(this.tr_draw_data.trans_id, this.mouse_pos);
						break;
				}
				break;

			case 'MOUSEMOVE':
				this.model.set_transition_endpoint(this.tr_draw_data.trans_id, this.mouse_pos);
				break

			case 'DRAWING_CTRL_WHEEL':
			case 'DRAWING_WHEEL':
			case 'DRAWING_SHIFT_WHEEL':
				this.view_wheel(event, data);
				this.model.set_transition_endpoint(this.tr_draw_data.trans_id, this.mouse_pos);
				break;

			case 'CLICK':
				this.model.add_transition_vertex(this.tr_draw_data.trans_id);
				break;
			
			case 'STATE_BORDER_CLICK':
				data.event.stopPropagation();
				const pos = this.gui.get_state_rel_pos(data.event, data.id);
				if (this.model.set_transition_end(this.tr_draw_data.trans_id, data.id, pos))
				{
					this.gui.set_cursor('auto');
					this.state = this.idle_state;
					this.gui.paths[this.tr_draw_data.trans_id].remove_handle_class('transition_handle_highlight_draw');
					this.gui.paths[this.tr_draw_data.trans_id].remove_ghost();
					this.tr_draw_data = {};
				}
				break;
		}
	}

	transition_dragging_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;

			case 'MOUSEMOVE':
				this.trans_drag(data);
				break

			case 'MOUSEUP':
				this.trans_drag_end(data);
				this.state = this.idle_state;
				break;
		}
	}

	transition_label_dragging_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;

			case 'MOUSEMOVE':
				this.trans_label_drag(data);
				break

			case 'MOUSEUP':
				this.trans_label_drag_end(data);
				this.state = this.idle_state;
				break;
		}
	}

	state_resizing_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;

			case 'MOUSEMOVE':
				this.state_resize(data);
				break

			case 'MOUSEUP':
				this.state_resize_end(data);
				this.state = this.idle_state;
				break;
		}
	}

	state_dragging_state(event, data)
	{
		switch(event)
		{
			case 'KEYDOWN':
				switch(data.code)
				{
					case 'Escape':
						this.gui.set_cursor('auto');
						this.state = this.idle_state;
						break;
				}
				break;
				
			case 'MOUSEMOVE':
				this.state_drag(data);
				break

			case 'MOUSEUP':
				this.state_drag_end(data);
				this.state = this.idle_state;
				break;
		}
	}

	set_state_text(state_id, text)
	{
		this.model.set_state_text(state_id, text);
		this.push_model_changes_to_gui();
	}

	create_state(pos)
	{
		this.model.make_new_state(pos);
	}

	create_initial_state(pos)
	{
		this.model.make_new_initial_state(pos);
	}

	state_drag_start(evt, state_id, drag_substates)
	{
		evt.preventDefault();
		const [ex, ey] = this.gui.get_absolute_pos(evt);
		const [sx, sy] = this.model.get_state(state_id).pos;
		this.drag_data.offset = [ex-sx, ey-sy];
		this.drag_data.state_id = state_id;
		this.drag_data.drag_substates = drag_substates;
	}
	
	state_resize_start(evt, state_id)
	{
		evt.preventDefault();

		this.resize_data.transitions = this.model.state_transitions(state_id);
		this.resize_data.state_id = state_id;
	}
	
	state_resize(evt)
	{
		evt.preventDefault();
		const state_id = this.resize_data.state_id;
		const size = this.gui.get_state_rel_pos(evt, state_id);
		this.model.resize_state(state_id, size);
	}

	state_resize_end(evt)
	{
		evt.preventDefault();
	}

	state_drag(evt)
	{
		evt.preventDefault();
		const [ex, ey] = this.gui.get_absolute_pos(evt);
		const [ox, oy] = this.drag_data.offset;
		const pos = [ex-ox, ey-oy];
		const state_id = this.drag_data.state_id;
		this.model.move_state(state_id, pos, this.drag_data.drag_substates);
	}

	state_drag_end(evt)
	{
		evt.preventDefault();
		this.model.update_parents();
	}

	render_state(state_id, state_data=null)
	{
		const state = state_data !== null ? state_data : this.model.get_state(state_id);

		const params = {
			id: 					state_id,
			title: 					state.title,
			pos: 					state.pos,
			size:					state.size,
			strings:				state.text.map(this.model.chop_text, this.model),
			type:					state.type,
			text_height:			this.model.options.text_height,
			on_header_mouse_down:	evt => {
				if (evt.shiftKey)
				{
					this.dispatch('STATE_HEADER_SHIFT_M_DOWN', {event: evt, id: state_id});
				}
				else
				{
					this.dispatch('STATE_HEADER_M_DOWN', {event: evt, id: state_id});
				}
			},
			on_header_click:		evt => {
				if (evt.ctrlKey)
				{
					this.dispatch('STATE_HEADER_CTRL_CLICK', {event: evt, id: state_id})
				}
				else
				{
					this.dispatch('STATE_HEADER_CLICK', {event: evt, id: state_id})
				}
			},
			on_corner_mouse_down:	evt => this.dispatch('STATE_RESIZE', {event: evt, id: state_id}),
			on_border_click:		evt => this.dispatch('STATE_BORDER_CLICK', {event: evt, id: state_id}),
			on_header_mouse_over:	evt => this.dispatch('STATE_HEADER_M_OVER', {event: evt, id: state_id}),
			on_header_mouse_leave:	evt => this.dispatch('STATE_HEADER_M_LEAVE', {event: evt, id: state_id}),
			on_txt_click:			evt => this.dispatch('TXT_CLICK', {event: evt}),
		};

		this.gui.render_state(params);
	}

	trans_drag_start(evt, trans_id)
	{
		evt.preventDefault();

		const p = this.gui.get_absolute_pos(evt);
		const line = this.model.transition_prepare_drag(trans_id, p);

		this.drag_data.trans_id = trans_id;
		this.drag_data.line = line;
		this.drag_data.label_width = this.gui.get_path_label_size(trans_id)[0];
		this.gui.paths[trans_id].add_handle_class('transition_handle_highlight_drag');
		this.gui.set_cursor('grab');
	}

	trans_split(evt, trans_id)
	{
		evt.preventDefault();

		const p = this.gui.get_absolute_pos(evt);
		this.model.transition_split(trans_id, p);
	}

	trans_drag(evt)
	{
		evt.preventDefault();

		const p = this.gui.get_absolute_pos(evt);
		const trans_id = this.drag_data.trans_id;
		const line = this.drag_data.line;
		this.model.transition_drag(trans_id, line, p, this.drag_data.label_width);
	}

	trans_drag_end(evt)
	{
		evt.preventDefault();
		this.model.simplify_tr_path(this.drag_data.trans_id);
		this.gui.paths[this.drag_data.trans_id].remove_handle_class('transition_handle_highlight_drag');
		this.gui.set_cursor('auto');
	}

	trans_label_drag_start(evt, trans_id)
	{
		evt.preventDefault();

		const [ex, ey] = this.gui.get_absolute_pos(evt);
		const [sx, sy] = this.model.get_transition(trans_id).label_pos;
		this.drag_data.offset = [ex-sx, ey-sy];
		this.drag_data.trans_id = trans_id;
		this.gui.set_cursor('grab');
	}

	trans_label_drag(evt)
	{
		evt.preventDefault();
		const [ex, ey] = this.gui.get_absolute_pos(evt);
		const [ox, oy] = this.drag_data.offset;
		const pos = [ex-ox, ey-oy];

		const trans_id = this.drag_data.trans_id;
		this.model.transition_label_drag(trans_id, pos);
	}

	trans_label_drag_end(evt)
	{
		evt.preventDefault();
		this.gui.set_cursor('auto');
	}

	render_transiton(trans_id, tr_data=null)
	{
		const tr = tr_data !== null ? tr_data : this.model.get_transition(trans_id);

		const params = {
			id:			trans_id,
			vertices:	tr.vertices,
			label:		this.model.chop_text(tr.label),
			label_pos:	tr.label_pos,
			on_mousedown:	evt => this.dispatch('TR_M_DOWN', {event: evt, id: trans_id}),
			on_dblclick:	evt => this.dispatch('TR_DBLCLICK', {event: evt, id: trans_id}),
			on_click:		evt => {
										if (evt.altKey && !evt.shiftKey && !evt.ctrlKey)
										{
											this.dispatch('TR_ALT_CLICK', {event: evt, id: trans_id});
										}
										else if (evt.shiftKey && evt.ctrlKey)
										{
											this.dispatch('TR_CTRL_SHIFT_CLICK', {event: evt, id: trans_id});
										}
										else if (evt.shiftKey)
										{
											this.dispatch('TR_SHIFT_CLICK', {event: evt, id: trans_id});
										}
										else
										{
											this.dispatch('TR_CLICK', {event: evt, id: trans_id});
										}
									},
			on_label_mousedown: evt => this.dispatch('TR_LABEL_M_DOWN', {event: evt, id: trans_id}),
			on_txt_click:		evt => this.dispatch('TXT_CLICK', {event: evt})
		};

		this.gui.render_transition(params);
	}
}

window.addEventListener('DOMContentLoaded', event => {window.app = new App(state_machine)});

// Ask before closing or reloading the tab while the drawing has unsaved
// changes. The browser shows its own dialog; its text can't be changed.
// Browsers only show it if the user has interacted with the page, so it
// doesn't appear when the computer slept and the tab is closed right after
// waking up without touching the page.
window.addEventListener('beforeunload', e => {
	if (window.app && window.app.changed())
	{
		e.preventDefault();
		e.returnValue = ''; // older browsers need this instead
	}
});
