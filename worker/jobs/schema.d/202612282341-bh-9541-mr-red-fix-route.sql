-- ── BH-9541 (BH-9532.2): Mr Red's fix levers and the loop check ───────────
-- No new table. One index on the existing mr_red_actions, the model route of
-- the pool fix agent, the knob rows of levers 20 and 30 and of the loop lib,
-- and the lane's placement row.
-- D1 is SQLite, not Supabase: RLS does not apply. Add-only: IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
-- Note: docs/notes/2026-11-28-BH-9541-mr-red-fix.md.

-- The loop check (bin/lib/mr-red-loop.sh mrr_loop_check) reads
-- GET /api/mr-red/actions?repo=&target=&lever=&limit=100: two equality
-- columns, then ORDER BY created_at DESC, id DESC. ix_mr_red_actions_repo
-- covers repo only, so it read the repo's whole history row by row.
-- EXPLAIN QUERY PLAN at 50,000 seeded rows over 20 repos and 2,000 targets
-- (worker/jobs/test/mr-red-loop-index.bh-9541.test.js):
--   SEARCH mr_red_actions USING INDEX ix_mr_red_actions_target (repo=? AND target=?)
CREATE INDEX IF NOT EXISTS ix_mr_red_actions_target ON mr_red_actions(repo, target, created_at DESC, id DESC);

-- The pool fix agent (bin/staff/mr-red.d/30-codefix.sh) calls agent-call with
-- the stage mr-red-fix, so it reads the route stage.mr-red-fix. Copied from
-- the first hub rung of stage.fix when that rung is claude, so no model
-- literal enters. One claude rung is the shape of every catalogued stage
-- outside the six two-rung roles (BH-2536, runner-routes.bh-1766 S2); an
-- operator adds a rung in the console. The NOT EXISTS
-- guards keep an operator's cut: a role with a model_route_changes row is
-- never put back. No route = no call (the row is not-configured).
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.mr-red-fix', m.position, m.model, m.runner, 'seed', '2026-11-28T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.fix' AND m.position = 0 AND m.runner = 'claude'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.mr-red-fix')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.mr-red-fix');

-- The knobs. Each reader's code fallback is the same value as the seed.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('staff.mr-red.fix_timeout_s','1800','BH-9541: seconds one pool fix agent call may run. Reader bin/staff/mr-red.d/30-codefix.sh (staff_knob; fallback 1800).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.verify_timeout_s','900','BH-9541: seconds one red/green check command may run on the pool. Reader bin/lib/mr-red-fix.sh mrf_run_checks (staff_knob; fallback 900).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.stuck_job_min','90','BH-9541: a check run in_progress longer than this many minutes is red as stuck:<name>. Reader bin/staff/mr-red-collect.d/20-pr-red.sh (fallback 90).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.drain_max','5','BH-9541: the most queued rows (a payload deduped by the one live mr-red lane run of a project) one work run fixes after its own payload. Reader bin/lib/mr-red-fix.sh mrf_drain (fallback 5).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.payload_runs_max','60','BH-9541: the most failed runs, and the most check names, that the payload of one pool fix carries. The row keeps every check name. Reader bin/lib/mr-red-fix.sh mrf_dispatch (fallback 60).','seed','2026-12-27T05:30:00Z'),
  ('staff.mr-red.prompt_log_lines','200','BH-9541: the most failing log lines (after the timestamp cut) one pool fix agent prompt carries. Reader bin/staff/mr-red.d/30-codefix.sh (fallback 200).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.verify_cmds_max','5','BH-9541: the most red/green check commands Mr Red reads from a failing log for one fix. Reader bin/lib/mr-red-fix.sh mrf_verify_cmds (fallback 5).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.fix_rounds_read_limit','500','BH-9541: the most claimed fix rounds of a project Mr Red reads to skip a ticket the resolver holds. Readers bin/lib/mr-red-fix.sh mrf_still_needed and bin/staff/mr-red-collect.d/20-pr-red.sh (fallback 500). The route takes 1 to 500: a larger value reads 500.','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.check_out_lines','40','BH-9541: the most lines of red/green check output kept for evidence. Reader bin/lib/mr-red-fix.sh mrf_run_checks (fallback 40).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.evidence_output_chars','2000','BH-9541: the most characters of check output in a still-red evidence row. Readers bin/staff/mr-red.d/20-mechanical.sh and 30-codefix.sh (fallback 2000).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.diagnosis_chars','500','BH-9541: the most characters of the fix agent diagnosis kept in evidence. Reader bin/staff/mr-red.d/30-codefix.sh (fallback 500).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.log_max_kb','512','BH-9541: the most KB of one failed job log Mr Red reads. Reader bin/lib/mr-red-fix.sh mrf_job_log (fallback 512).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.rerun_patterns','["The runner has received a shutdown signal.*",".*lost communication with the server.*","The operation was canceled\\.?","npm ERR! code ECONNRESET","fatal: unable to access .*: Connection reset by peer"]','BH-9541: JSON array of regexes, each matched against a WHOLE failed job log line (the timestamp and ##[error] cut off); a match is a transient failure and lever 20 reruns the failed jobs. Reader bin/staff/mr-red.d/20-mechanical.sh (fallback the same list). source: assumed (GitHub Actions runner messages).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.lint_exempt_markers','{}','BH-9541: JSON map of a lint-line regex to that lint''s inline exemption marker (the lint-misread variable fix). Empty = the class matches nothing. Reader bin/staff/mr-red.d/20-mechanical.sh (fallback {}).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.secret_sources','{}','BH-9541: JSON map of a secret NAME to <envfile>:<VAR>, where a credential re-seat reads the value. Empty = not-configured. Reader bin/staff/mr-red.d/30-codefix.sh (fallback {}).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.own_pr_labels','mr-red','BH-9541: comma list of labels on the PRs Mr Red opens. Never the merge-queue label. Reader bin/staff/mr-red.d/30-codefix.sh (fallback mr-red).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.main_ticket_labels','ai-build,hotfix','BH-9541: comma list of labels on the main-side ticket filed when the code fix loops. Reader bin/staff/mr-red.d/30-codefix.sh (fallback ai-build,hotfix).','seed','2026-11-28T00:00:00Z'),
  ('staff.mr-red.ticket_line_min_chars','12','BH-9541: the least characters of the ticket quote that lets the fix agent edit a test (report kind test-pins-ticket). A shorter quote is in every ticket. Reader bin/staff/mr-red.d/30-codefix.sh (fallback 12). source: assumed.','seed','2026-12-27T22:00:00Z'),
  ('staff.mr-red.git_token_min_life_s','600','BH-9541: seconds of life left that Mr Red asks of the repo token before one git fetch, merge or push on the pool. Reader bin/lib/mr-red-fix.sh mrf_git_auth (fallback 600).','seed','2026-12-27T05:30:00Z'),
  ('staff.mr-red.transient_retry_max','2','BH-9541: the most retries (approach <base>:r<k>) of one fix that ended for a transient reason, on one head. 0 = no retry. Reader bin/lib/mr-red-loop.sh mrr_transient_retry_max (fallback 2).','seed','2026-12-27T05:30:00Z'),
  ('staff.mr-red.kept_fix_max_chars','9000','BH-9541: the most characters of the git pack (base64) that keeps a paid fix in its row until a retry pushes it. One row holds at most 16384 characters of evidence. Reader bin/staff/mr-red.d/30-codefix.sh _mrr_cf_keep (fallback 9000).','seed','2026-12-28T22:50:00Z'),
  ('staff.mr-red.protected_heads','develop,staging,production,release','BH-9541: comma list of long-lived branches Mr Red never pushes to, beside main, master and the PR base. Reader bin/lib/mr-red-fix.sh _mrf_ref_protected (fallback the same list).','seed','2026-12-29T02:30:00Z'),
  ('staff.mr-red.required_checks','{"example-org/cromford":["Syntax + shellcheck + config integrity","Test determinism lint","Pure-logic gate fixtures","Tests cannot touch a real harness","Mission Control SPA — unit tests + build","Jobs worker — routes + schema","Prompt replay evals (prompts/** only)"]}','BH-9541: JSON map of a repo to its required check names, read when branch protection cannot be read (403 or 404). A repo with no list: every failed check counts, an advisory one too. The seed is the check-success list of .mergify.yml. Reader bin/staff/mr-red-collect.d/20-pr-red.sh (fallback {}: a repo name may not be in code).','seed','2026-12-29T02:30:00Z'),
  ('staff.mr-red.dispatch_stale_min','240','BH-9541: minutes without an update after which a dispatched mechanical or codefix row is stale. Reader bin/lib/mr-red-loop.sh mrr_dispatch_stale_min (fallback 240).','seed','2026-12-27T05:30:00Z'),
  ('staff.mr-red.main_ticket_dedupe_h','24','BH-9541: hours in which one repo and red check gets at most one main-side ticket. Reader bin/lib/mr-red-loop.sh mrr_main_ticket_dedupe_h (fallback 24).','seed','2026-12-27T05:30:00Z');

-- Where the lane's pool work runs. Reader bin/lib/lane-placement.sh (no row =
-- lane_placement.default, seeded hub). Kill value: hub.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane_placement.mr-red','fly','BH-9541: Mr Red''s pool work (lane mr-red) runs on the Fly lane machines. Kill value: hub. Reader bin/lib/lane-placement.sh; no row = lane_placement.default.','seed','2026-12-27T05:30:00Z');
