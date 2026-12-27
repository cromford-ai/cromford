-- ── BH-8920 (BH-7913.3): members and roles for the hosted product board ────
-- People (and, in a later wave, agents) on one project's hosted board, their
-- browser sessions (the `hbm` cookie) and their invites. The routes are
-- src/routes/hosted-board-members.js, mounted inside the hosted-board open
-- family. The SQL text of every hot read is a named constant in
-- src/lib/hosted-board.js, and test/hosted-board-members-explain.bh-8920.test.js
-- runs EXPLAIN QUERY PLAN on those same strings at 5,000 members, 20,000
-- sessions and 10,000 invites. Doc: docs/HOSTED-BOARD-MEMBERS.md.
--
-- TABLES
--   hosted_board_members   one row per person (or agent) on a project's board.
--                          kind person|agent and role owner|member|viewer|system
--                          are validated text (the code's sets), not CHECK lists.
--                          email is trimmed and lowercased; NULL for an agent.
--                          A member is revoked (revoked_at), never deleted.
--   hosted_board_sessions  sha256 hex of an `hbm` cookie value; the value itself
--                          is never stored. Expires at expires_at.
--   hosted_board_invites   one row per invite. The token is signed (HMAC) and
--                          never stored; the row holds the id and the expiry.
--                          accepted_at + session_id is the single-use claim.
--
-- INDEXES. Each query and the index that serves it:
--   invite dedup     WHERE project=?1 AND email=?2   ux_hosted_board_members_email
--                    (NULL emails are distinct in SQLite, so agents never clash)
--   members list     WHERE project=?1 ORDER BY invited_at, id LIMIT ?2
--                    idx_hosted_board_members_list
--   member by id     WHERE id=?1 AND project=?2   the primary key
--   session check    WHERE token_hash=?1 ...   the sessions primary key, then
--                    the members primary key (MEMBER_SESSION_SQL)
--   session revoke   WHERE project=?1 AND member_id=?2 AND revoked_at IS NULL
--                    idx_hosted_board_sessions_member
--   pending invites  WHERE project=?1 AND member_id IN (json_each) AND
--                    accepted_at IS NULL AND revoked_at IS NULL
--                    idx_hosted_board_invites_member (also supersede, revoke)
--   invite by id     WHERE id=?1 AND project=?2   the primary key
--   retention ids    WHERE expires_at < ?1 ORDER BY expires_at
--                    idx_hosted_board_sessions_expires
--                    WHERE created_at < ?1 ORDER BY created_at
--                    idx_hosted_board_invites_created
--
-- RETENTION (src/routes/retention.d/bh-8920-hosted-board-members.js, on the
-- hourly bin/d1-retention.sh lane; retention.dry_run applies). A session is
-- deleted when its expires_at is older than retention.hosted_board_sessions.days
-- (a revoked session has an expires_at too, so it ages out the same way). An
-- invite is deleted when its created_at is older than
-- retention.hosted_board_invites.days. Members have no rule: a handful of rows
-- per project, revoked and never deleted (the no-retention line below).
-- D1 is SQLite, not Supabase, so RLS does not apply. Only IF NOT EXISTS and
-- INSERT OR IGNORE, so a re-apply through bin/harness-sync.sh is a no-op.
-- no-retention: hosted_board_members bounded: tens of people per project board; a member is revoked (revoked_at), never deleted
CREATE TABLE IF NOT EXISTS hosted_board_members (
  id TEXT PRIMARY KEY,
  project TEXT NOT NULL,
  kind TEXT NOT NULL DEFAULT 'person',
  email TEXT,
  display_name TEXT NOT NULL,
  role TEXT NOT NULL,
  invited_by TEXT,
  invited_at TEXT NOT NULL,
  accepted_at TEXT,
  revoked_at TEXT,
  updated_at TEXT NOT NULL
);
CREATE UNIQUE INDEX IF NOT EXISTS ux_hosted_board_members_email ON hosted_board_members(project, email);
CREATE INDEX IF NOT EXISTS idx_hosted_board_members_list ON hosted_board_members(project, invited_at, id);
CREATE TABLE IF NOT EXISTS hosted_board_sessions (
  token_hash TEXT PRIMARY KEY,
  id TEXT NOT NULL,
  project TEXT NOT NULL,
  member_id TEXT NOT NULL,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  revoked_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_hosted_board_sessions_member ON hosted_board_sessions(project, member_id);
CREATE INDEX IF NOT EXISTS idx_hosted_board_sessions_expires ON hosted_board_sessions(expires_at);
CREATE TABLE IF NOT EXISTS hosted_board_invites (
  id TEXT PRIMARY KEY,
  project TEXT NOT NULL,
  member_id TEXT NOT NULL,
  role TEXT NOT NULL,
  invited_by TEXT,
  created_at TEXT NOT NULL,
  expires_at TEXT NOT NULL,
  accepted_at TEXT,
  session_id TEXT,
  revoked_at TEXT,
  mail_status TEXT,
  mail_id TEXT
);
CREATE INDEX IF NOT EXISTS idx_hosted_board_invites_member ON hosted_board_invites(project, member_id, expires_at);
CREATE INDEX IF NOT EXISTS idx_hosted_board_invites_created ON hosted_board_invites(created_at);
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('hosted_board.invite_expiry_days','7','BH-8920: days a hosted-board invite link stays valid (an integer >= 1); then accept answers 410','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.member_session_days','30','BH-8920: days a hosted-board member session (the hbm cookie) lasts (an integer >= 1)','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.members_page_max','500','BH-8920: members one GET /api/hosted-board/<p>/members answers (an integer >= 1); more sets truncated','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.display_name_max_chars','120','BH-8920: characters of a hosted-board member display name (an integer >= 1); a longer one is a 400','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.mail_timeout_ms','10000','BH-8920: milliseconds the invite mail call to the vendor may take (an integer >= 1); then mail failed (timeout)','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.mail_from','','BH-8920: sender address of the hosted-board invite mail; empty means mail is not configured and the invite answers inviteUrl','seed','2026-12-14T22:55:00Z'),
  ('hosted_board.console_origin','https://console.example.pages.dev','BH-8920: origin of the console that serves the accept-invite page (/board/<p>/accept)','seed','2026-12-14T22:55:00Z'),
  ('retention.hosted_board_sessions.days','30','BH-8920: days after expires_at a hosted_board_sessions row is kept before the retention lane deletes it (0 = off)','seed','2026-12-14T22:55:00Z'),
  ('retention.hosted_board_invites.days','30','BH-8920: days after created_at a hosted_board_invites row is kept before the retention lane deletes it (0 = off)','seed','2026-12-14T22:55:00Z');
