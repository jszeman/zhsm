// A collapsible message panel at the bottom of the editor.
//
// Messages have a level ('info', 'ok', 'warn' or 'error') and a text that
// may span several lines. An error opens the panel; other messages only
// update the badge while it is collapsed. The open state and the height
// are kept in localStorage.

const STORE_OPEN = 'zgui.terminal.open';
const STORE_HEIGHT = 'zgui.terminal.height';
const MIN_HEIGHT = 60;
const MAX_ENTRIES = 1000;

// The time of day as 24-hour HH:MM:SS, whatever the browser's locale.
function clock(date)
{
	const pad = n => String(n).padStart(2, '0');
	return `${pad(date.getHours())}:${pad(date.getMinutes())}:${pad(date.getSeconds())}`;
}

export class Terminal
{
	constructor(root)
	{
		this.root = root;
		this.header = root.querySelector('.terminal-header');
		this.body = root.querySelector('.terminal-body');
		this.badge = root.querySelector('.terminal-badge');
		this.toggle_btn = root.querySelector('.terminal-toggle');
		this.clear_btn = root.querySelector('.terminal-clear');
		this.resizer = root.querySelector('.terminal-resizer');

		this.unread = 0;

		const height = parseInt(localStorage.getItem(STORE_HEIGHT));
		this.set_height(Number.isFinite(height) ? height : 180);
		this.set_open(localStorage.getItem(STORE_OPEN) === 'true');

		this.header.addEventListener('click', e => {
			if (e.target === this.clear_btn) return;
			this.toggle();
		});
		this.clear_btn.addEventListener('click', () => this.clear());
		this.resizer.addEventListener('mousedown', e => this.start_resize(e));

		// Keep the editor's handlers out of the panel: no drawing actions
		// while selecting text here.
		for (const name of ['mousedown', 'click', 'dblclick', 'wheel']) {
			root.addEventListener(name, e => e.stopPropagation());
		}
	}

	// `action`, if given, runs when the entry is clicked (e.g. to show where
	// an error is in the drawing).
	log(level, text, action)
	{
		const entry = document.createElement('div');
		entry.className = `terminal-entry terminal-${level}`;
		if (action) {
			entry.classList.add('terminal-action');
			entry.title = 'Click to show it in the drawing';
			entry.addEventListener('click', () => {
				// Not when the click ends a text selection.
				if (window.getSelection().isCollapsed) action();
			});
		}

		const time = document.createElement('span');
		time.className = 'terminal-time';
		time.textContent = clock(new Date());

		const msg = document.createElement('span');
		msg.className = 'terminal-text';
		msg.textContent = text;

		entry.append(time, msg);

		// Follow the output unless the user scrolled up to read something.
		const at_bottom = this.body.scrollHeight - this.body.scrollTop - this.body.clientHeight < 4;
		this.body.append(entry);
		while (this.body.childElementCount > MAX_ENTRIES) {
			this.body.firstElementChild.remove();
		}
		if (level === 'error') {
			this.set_open(true);
		} else if (!this.is_open) {
			this.unread++;
			this.update_badge();
		}
		if (at_bottom || level === 'error') {
			this.body.scrollTop = this.body.scrollHeight;
		}
	}

	info(text, action)  { this.log('info', text, action); }
	ok(text, action)    { this.log('ok', text, action); }
	warn(text, action)  { this.log('warn', text, action); }
	error(text, action) { this.log('error', text, action); }

	clear()
	{
		this.body.replaceChildren();
		this.unread = 0;
		this.update_badge();
	}

	toggle()
	{
		this.set_open(!this.is_open);
	}

	set_open(open)
	{
		this.is_open = open;
		this.root.classList.toggle('open', open);
		this.toggle_btn.textContent = open ? '▾' : '▴';
		this.toggle_btn.title = open ? 'Collapse' : 'Expand';
		localStorage.setItem(STORE_OPEN, open);
		if (open) {
			this.unread = 0;
			this.body.scrollTop = this.body.scrollHeight;
		}
		this.update_badge();
	}

	set_height(px)
	{
		const max = Math.max(MIN_HEIGHT, window.innerHeight - 100);
		this.height = Math.min(Math.max(px, MIN_HEIGHT), max);
		this.body.style.height = `${this.height}px`;
	}

	update_badge()
	{
		this.badge.hidden = this.unread === 0;
		this.badge.textContent = this.unread;
	}

	start_resize(e)
	{
		e.preventDefault();
		e.stopPropagation();
		if (!this.is_open) this.set_open(true);

		const start_y = e.clientY;
		const start_h = this.height;
		const move = ev => this.set_height(start_h + start_y - ev.clientY);
		const up = () => {
			window.removeEventListener('mousemove', move, true);
			window.removeEventListener('mouseup', up, true);
			localStorage.setItem(STORE_HEIGHT, this.height);
		};
		window.addEventListener('mousemove', move, true);
		window.addEventListener('mouseup', up, true);
	}
}
