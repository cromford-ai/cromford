import { render } from 'preact';
import { html } from './router.js';
import { App } from './app.js';
import { publicScreenFor } from './screens/board/accept.js';
import { BoardEntry } from './screens/board/member-shell.js';
import { api } from './api.js';
import { syncFleetDefault } from './theme/apply.js';
import { initSentry } from './lib/error-report.js';
import './styles.css';
import './sidemenu.css';
import './phone-floor.css';
import './ui/TrackerSheets.css';
import './settings-shell.css';
import './ai-accounts.css';
import './onboard.css';
import './project-ready.css';
import './signals.css';
import './period-picker.css';
import './period-report.css';
import './board.css';

// Off unless VITE_SENTRY_DSN was set at build time (BH-5619).
initSentry(import.meta.env);

// A public page (the hosted board's accept-invite page, BH-8920) renders bare:
// the person who opens it has no operator session, and the App shell would
// show NOT SIGNED IN. Every other path renders the App, but a board member's
// session gets the board pages in their own shell (BoardEntry). The fleet theme sync
// below still runs on every path: it catches its own read failure (BH-8920
// round 2; tests/theme-engine-console.bh-4844-test.sh pins that line).
const publicScreen = publicScreenFor(window.location.pathname);
render(publicScreen
  ? html`<${publicScreen.Component} ...${publicScreen.params} />`
  : html`<${BoardEntry} App=${App} />`, document.getElementById('app'));

// The boot script in <head> already painted the theme. This reads the fleet
// default row once, caches it for the next load, and repaints only when the
// viewer has no pick of their own and the row names a different theme. It
// never blocks the first render, and a failed read changes nothing.
syncFleetDefault(api).catch((err) => console.warn('theme: fleet default sync failed', err));
