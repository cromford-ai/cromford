# Mission Control PROJECT ACCOUNTS (BH-1657)

**What it is:** a section on the hub tab of `/settings` listing every fleet
project and the Claude account it bills. A project with a label (e.g.
`own:project-3`) runs every claude call on that account's token and never on the
shared project-6/max accounts. "shared pool" means no pin.

**How a user reaches it:** sign in to Mission Control → nav → SETTINGS → the
HUB tab (the default) → scroll below HUB LANES to PROJECT ACCOUNTS.

**Key routes/screens:**
- `/settings` — hub tab; the section is not shown on a project tab
- `/settings?project=<project>` — where each project cell links

**Selectors:**
- `role=table` inside the section titled `PROJECT ACCOUNTS`
- `role=textbox[name="account label for <project>"]` — the label input
- `role=button[name="SET"]` — appears when the input differs from the stored label
- column headers are buttons titled `sort by …` with `aria-sort`

**Preconditions / seed needs:** the hub lane status must answer (it supplies
the fleet project list); `GET /api/settings` supplies the `account.*` rows. No
row = "shared pool".

**Verify it works:** type a label and press SET → the in-app confirm modal
reads "<project> will bill account <label>" (Escape cancels) → confirm → the
row shows the label and SET BY `console`. `shared` unpins ("goes back to the
shared pool"). A value starting `sk-`, containing `/` or `..`, shows an inline
refusal and SET is disabled; the worker also answers 400 for it.

**Manual-only / not automatable:** setting a label changes which account real
builds bill on every box within the 60 s settings cache. Do not drive SET on
production except to set the intended pin; read-only checks (sort, links,
refusal text) are safe.

## AUTH, RUNNER LOCK, DAILY CEILING (BH-9473)

**What they are:** three more columns, in this order: PROJECT, AUTH, ACCOUNT,
RUNNER LOCK, DAILY CEILING, SET BY, UPDATED. AUTH is `claude_auth.<project>`
(`oauth` when no row, or `api-key`). RUNNER LOCK is `runner_lock.<project>`
(`claude`, or none). DAILY CEILING is `cost_ceiling.<project>` (dollars, `0`,
or `off`; the lower of it and the project budget wins).

**Selectors:**
- `role=combobox[name="auth for <project>"]` (options `oauth`, `api-key`) + `SET`
- `role=combobox[name="runner lock for <project>"]` (options `none`, `claude`) + `SET`;
  a locked row shows `claude` and "clear it with bin/protected-setting.sh"
- `role=textbox[name="daily ceiling for <project>"]` + `SET`
- an api-key row shows a chip `secret set` / `secret missing` / `secret unknown`
  (from `GET /api/project-secrets/names?project=<p>`, the NAME
  `ANTHROPIC_API_KEY_<PROJECT>` only), and its account input, SET and
  CHOOSE… are disabled with "API key project: it pays with its own key, so no
  account or pool applies".

**Preconditions:** an AUTH or RUNNER LOCK write needs the owner proof: an
Access-verified owner (`BOX_OPS_OWNERS`), with `BOX_OPS_TOKEN` set on the
worker and on Pages. The console sends these two rows to `PUT settings/owner`,
the coord fragment row flagged `boxOps`
(`console-ui/functions/_lib/coord-writes.d/9473-settings-owner.js`); the
worker route `PUT /api/settings/owner` admits only those two prefixes. Without the
proof the worker answers 403 `code: human_proof_required` and the screen shows
"needs the owner proof: sign in through Cloudflare Access as an owner, or use
bin/protected-setting.sh". A project name outside `[a-z0-9_-]` cannot hold an
auth row: both selects are disabled.

**Verify it works:** type `sk-ant-api03-x` in DAILY CEILING → an inline
refusal that does not repeat the input, and SET is disabled. Type `0` → SET →
the confirm says it "refuses every call". These checks are read-only until you
confirm.

**Manual-only:** an AUTH or RUNNER LOCK write changes billing and vendor
routing on every box within the 60 s settings cache. Do not drive it on
production except for the intended change.
