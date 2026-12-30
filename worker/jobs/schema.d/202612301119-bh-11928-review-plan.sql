-- ── BH-11928: the review router, its plan ledger and the access lens ───────
-- For each (repo, PR, head) bin/lib/review-specialists.sh picks the specialist
-- lenses from the trigger rows below, with no model call, and stores the plan
-- and each lens result in review_plan.
--
-- The trigger rows: key review.specialist.<lens>.<rule>, value path:<ERE>,
-- diff:<ERE>, ticket:<ERE>, tier:<low|medium|high> or off, note = the reason.
-- catalog/review-specialists.tsv is their source; test W6 of
-- worker/jobs/test/review-plan.bh-11928.test.js proves the two are equal.
-- D1 is SQLite, not Supabase: RLS does not apply; the worker bearer is the
-- boundary. INSERT OR IGNORE seeds only: a re-apply keeps an operator's value.
-- [A]LTER and [D]ROP in a pattern match the plain words. The schema tests read a
-- plain word anywhere in this file as a statement, and it is only text here.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('review.specialist.access.new-table','diff:CREATE TABLE|^[+-]?[[:space:]]*model[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\{','the diff adds or removes a table, so who can read its rows must be checked','seed','2026-12-28T00:00:00Z'),
  ('review.specialist.access.perm-diff','diff:ALWAYS_OPEN|ROW LEVEL SECURITY|(CREATE|[A]LTER|[D]ROP) POLICY|can_?(view|see|access|edit|manage)|(require|has|assert|check)_?(role|permission|access|member)|viewer_?(id|role|scope|can)|(section|screen)[_-]?gate','the diff changes a permission check, a row policy or a screen gate','seed','2026-12-28T00:00:00Z'),
  ('review.specialist.access.perm-path','path:permission|visib|scope-?guard|(^|[/._-])(rls|access|gates?|gated|roles?|viewers?)([/._-]|$)','the diff changes a permission, visibility, role or gate file','seed','2026-12-28T00:00:00Z'),
  ('review.specialist.access.ticket','ticket:permission|visibility|who (can|may) (see|view|read|open|edit)','the ticket is about who can see or change something','seed','2026-12-28T00:00:00Z'),
  ('review.specialist.access.tier-high','tier:high','the risk tier of the head is high, so a specialist from another vendor reads it','seed','2026-12-28T00:00:00Z');
-- The knobs. Every reader has the same value as its code fallback.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('review.specialists_mode','shadow','BH-11928: off | shadow | enforce. shadow = plan and run the specialist lenses and record them, hold nothing; enforce = a head is merge-ready only when every planned lens stands. review.specialists_mode.<project> wins. Code fallback shadow','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.usd_cap_day','20','BH-11928: the specialist lenses spend at most this many USD per UTC day; a call that would pass it is not made and the lens stays owed. Raise it before enforce (code fallback 20)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.call_budget_usd','3','BH-11928: the budget of one lens call, USD (code fallback 3)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.timeout_s','1200','BH-11928: the time limit of one lens call, seconds; the lane deadline also limits it (code fallback 1200)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.min_left_s','300','BH-11928: a lens call starts only when the review has at least this many seconds left (code fallback 300)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.no_tools_probe_s','30','BH-11928: the time limit of the local check that a codex command line gives the model no tool, seconds; it runs before each lens call off claude (1..600; code fallback 30)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.max_diff_bytes','200000','BH-11928: the diff in a lens prompt is cut at this many bytes (code fallback 200000)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.pack_bytes','40000','BH-11928: the reader pack in a lens prompt is cut at this many bytes (code fallback 40000)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.attempts_max','3','BH-11928: a lens runs at most this many times on one head; a transient end gives its attempt back (1..20; code fallback 3)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.retry_after_s','1800','BH-11928: a running lens row older than this can be claimed again, seconds; keep it above timeout_s (60..86400; code fallback 1800)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.owed_window_h','72','BH-11928: a lens row older than this is no longer retried, hours (1..720; code fallback 72)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.owed_per_tick','3','BH-11928: heads with an owed lens that one lead review tick sends back (code fallback 3)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.author_vendor_default','anthropic','BH-11928: the author vendor of a head whose ticket has no execute cost row (code fallback anthropic)','seed','2026-12-28T00:00:00Z'),
  ('review.specialists.list_max','200','BH-11928: the most rows one GET /api/review-plan or /owed answers (1..2000; code fallback 200)','seed','2026-12-28T00:00:00Z'),
  ('retention.review_plan.days','400','BH-11928: review_plan rows older than this are deleted (rule review_plan.age; code fallback 400)','seed','2026-12-28T00:00:00Z');
-- review-access: the access lens route. Every hub lead.review rung is copied, so
-- the lens has the strength of the lead review. No model literal enters. The NOT
-- EXISTS guards are the BH-9047 guards: a role with a hub model_route_changes row
-- is the operator's and is never put back.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'review-access', l.position, l.model, l.runner, 'seed', '2026-12-28T00:00:00Z'
  FROM model_routes l
  WHERE l.project IS NULL AND l.role = 'lead.review'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'review-access')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'review-access');
-- A high-risk head needs a reviewer of another vendor than its author. When the
-- copy has no codex rung of its own, the first codex rung of stage.execute goes
-- last. The prompt holds untrusted text: claude gets Read, Grep and Glob, and codex,
-- openrouter and fireworks run with no tools (bin/lib/codex-no-tools.sh). A rung on
-- any other runner refuses before the call, and the next rung is tried.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'review-access',
    (SELECT MAX(p.position) + 1 FROM model_routes p WHERE p.project IS NULL AND p.role = 'review-access'),
    e.model, e.runner, 'seed', '2026-12-28T00:00:00Z'
  FROM model_routes e
  WHERE e.project IS NULL AND e.role = 'stage.execute' AND e.runner = 'codex' AND e.model NOT LIKE '%claude%'
    AND EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'review-access')
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'review-access'
                      AND x.runner = 'codex' AND x.model NOT LIKE '%claude%')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'review-access')
  ORDER BY e.position LIMIT 1;
-- stage.review-access: the BH-2536 rule (every agent-call stage has a rung-0
-- stage route), copied from stage.execute rung 0 the way stage.disprove is.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.review-access', 0, m.model, m.runner, 'seed', '2026-12-28T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.execute' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.review-access')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.review-access');
-- review_plan: one row per planned lens per head, plus one lens='router' row that
-- proves the router ran (no row at all = it did not). Routes and the only
-- writer: worker/jobs/src/routes/review-plan.js.
-- Retention: rule review_plan.age (src/routes/retention.d/bh-11928-review-plan.js)
-- deletes rows older than retention.review_plan.days.
CREATE TABLE IF NOT EXISTS review_plan (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  repo TEXT NOT NULL,                    -- owner/name
  pr INTEGER NOT NULL,
  head_sha TEXT NOT NULL,                -- full 40-hex
  lens TEXT NOT NULL,                    -- router | access | a later lens
  reason TEXT NOT NULL,                  -- why the lens was planned; on the router row, what it decided
  trigger_rule TEXT,                     -- the <rule> of the settings row that matched first
  requested_at TEXT NOT NULL,
  status TEXT NOT NULL,                  -- planned | running | done | failed | superseded
  verdict TEXT,                          -- MERGE | MERGE-WITH-NOTES | BLOCK, only on a done lens
  verdict_ref TEXT,                      -- where the answer is; carried:<sha12> = the same diff was reviewed on that head
  reviewer_model TEXT,
  reviewer_runner TEXT,
  reviewer_vendor TEXT,
  author_vendor TEXT,                    -- the vendor of the model that wrote the code
  vendor_required INTEGER NOT NULL DEFAULT 0, -- 1 = the head is high risk: a lens of another vendor must stand
  block_class TEXT,                      -- the classes of a BLOCK, a comma list
  cost_usd REAL,                         -- the sum of the known costs of its runs; NULL = unknown, never 0 for unknown
  diff_fp TEXT,                          -- sha256 of the diff; NULL = the diff was not read whole, never carried
  mode TEXT NOT NULL,                    -- off | shadow | enforce, when it was planned
  runs INTEGER NOT NULL DEFAULT 0,       -- the claim number; it only goes up, and a result names it
  attempts INTEGER NOT NULL DEFAULT 0,   -- runs that count against attempts_max (a transient end is given back)
  project TEXT,
  detail TEXT,
  updated_at TEXT NOT NULL               -- on a running row, when it was claimed
);
-- one index per query (BH-6730); EXPLAIN at 20 000 rows is test W7:
--   upsert, claim, result, ready: (repo, head_sha[, lens, pr])               -> idx_review_plan_key
--   show, carry, supersede: WHERE repo AND pr ORDER BY id                    -> idx_review_plan_pr
--   owed: WHERE status IN (..) AND repo AND requested_at >= ?                -> idx_review_plan_status
--   retention: WHERE requested_at < ? ORDER BY requested_at                  -> idx_review_plan_requested
CREATE UNIQUE INDEX IF NOT EXISTS idx_review_plan_key ON review_plan(repo, head_sha, lens, pr);
CREATE INDEX IF NOT EXISTS idx_review_plan_pr ON review_plan(repo, pr, id);
CREATE INDEX IF NOT EXISTS idx_review_plan_status ON review_plan(status, repo, requested_at);
CREATE INDEX IF NOT EXISTS idx_review_plan_requested ON review_plan(requested_at);
