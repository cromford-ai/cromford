-- ── BH-11957 (F223): egress allowlist rows for plan, fix, triage and qa ──────
-- eg_hosts (bin/lib/egress.sh) reads egress.stage.<stage>.hosts per stage call.
-- These four stages read untrusted text and had no row, so they ran with open
-- network. plan, fix and triage get the execute list plus GitHub and the hosts
-- whose app serves a product board (fleet.conf, column 4). qa gets that too, plus
-- the preview hosts, the production domains of fleet.conf and Clerk: a preview's
-- sign-in loads the Clerk API and the app's own clerk.<domain>.
-- triage also gets each production host of fleet.conf, by its exact name: its
-- close-out step reads the shipped screen (bin/verify-claims.sh).
-- staging.project-3.life is there because the project-3 prompt checks a merge on staging.
-- Two hub lanes get an explicit `off` row, read before the stage row: medic and
-- alert-triage repair boxes over ssh as root, which no host list can hold. Delete
-- the row, or give it a host list, to fence the lane.
-- With no row a stage gets the built-in list of bin/lib/egress.sh and one alert a
-- day. `off` is the only value that removes the fence.
-- PUT /api/settings takes 256 characters for these keys, so an operator can set
-- `off` or a shorter list there, but cannot save one of these lists back.
-- No table is created here, so no index applies (rows of the settings table).
-- INSERT OR IGNORE: a re-apply changes nothing and an operator's value stays.
-- One seed per statement.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.plan.hosts','api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai generativelanguage.googleapis.com registry.npmjs.org registry.yarnpkg.com pypi.org files.pythonhosted.org github.com api.github.com codeload.github.com *.githubusercontent.com os.project-1.example os.project-2.example os.project-3.example os.project-4.example os.project-8.example os.project-9.example','BH-11957: hosts a plan stage process may reach through the egress proxy; space/comma list of host, *.suffix, host:port; off = unfenced','seed','2026-12-29T00:05:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.fix.hosts','api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai generativelanguage.googleapis.com registry.npmjs.org registry.yarnpkg.com pypi.org files.pythonhosted.org github.com api.github.com codeload.github.com *.githubusercontent.com os.project-1.example os.project-2.example os.project-3.example os.project-4.example os.project-8.example os.project-9.example','BH-11957: hosts a fix stage process may reach through the egress proxy; space/comma list of host, *.suffix, host:port; off = unfenced','seed','2026-12-29T00:05:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.triage.hosts','api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai generativelanguage.googleapis.com registry.npmjs.org registry.yarnpkg.com pypi.org files.pythonhosted.org github.com api.github.com codeload.github.com *.githubusercontent.com os.project-1.example os.project-2.example os.project-3.example os.project-4.example os.project-8.example os.project-9.example project-5.example project-7.example cromford.ai os.example.com project-21.example project-4.example project-12.example project-14.example project-13.example staging.project-3.life','BH-11957: hosts a triage stage process may reach through the egress proxy; space/comma list of host, *.suffix, host:port; off = unfenced','seed','2026-12-29T00:05:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.qa.hosts','api.anthropic.com platform.claude.com api.x.ai api.openai.com chatgpt.com auth.openai.com openrouter.ai api.fireworks.ai generativelanguage.googleapis.com registry.npmjs.org registry.yarnpkg.com pypi.org files.pythonhosted.org github.com api.github.com codeload.github.com *.githubusercontent.com os.project-1.example os.project-2.example os.project-3.example os.project-4.example os.project-8.example os.project-9.example *.vercel.app project-7.example project-14.example *.pages.dev *.project-1.example *.project-2.com *.project-3.life *.project-4.example project-4.example *.project-8.example *.project-9.example *.example.com project-5.example *.project-5.example cromford.ai *.cromford.ai project-21.example *.project-21.example project-12.example *.project-12.example project-13.example *.project-13.example api.clerk.com *.clerk.com *.clerk.accounts.dev','BH-11957: hosts a qa stage process may reach through the egress proxy; space/comma list of host, *.suffix, host:port; off = unfenced','seed','2026-12-29T00:05:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.triage.hosts.medic','off','BH-11957: bin/alerts-medic.sh repairs boxes over ssh, so its triage calls run unfenced; a host list fences them','seed','2026-12-29T00:05:00Z');
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('egress.stage.triage.hosts.alert-triage','off','BH-11957: bin/alert-triage.sh repairs boxes over ssh, so its triage calls run unfenced; a host list fences them','seed','2026-12-29T00:05:00Z');
