-- ── BH-11929: the send-money lens of the review router ─────────────────────
-- Seeds only, no table: the trigger rows of the lens and its two model routes. The
-- router, the ledger and the knobs are in 202612301119-bh-11928-review-plan.sql.
-- catalog/review-specialists.tsv is the source of the trigger rows; test W6 of
-- worker/jobs/test/review-plan.bh-11928.test.js proves that the two are equal.
-- INSERT OR IGNORE: a re-apply keeps an operator's value.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('review.specialist.send-money.money-diff','diff:stripe[.(_]|payment_?(intent|method)|invoice|refund|billable|usage_?(record|event|cap)|unit_?(cost|price)|(daily|day|spend|usd|budget|send)_?(cap|limit|ceiling)','the diff changes a payment, a price, a cap or a spend limit','seed','2026-12-31T00:00:00Z'),
  ('review.specialist.send-money.send-diff','diff:(send|deliver)_?(e?mail|sms|message|telegram|slack|webhook|reply)|(messages|emails|drafts)\.send|send_?(log|gate|cap|queue|window|limit)|already[_ -]?sent|sendgrid|resend[.(]|twilio|postmark|mailgun|nodemailer|postMessage\(|api\.telegram','the diff changes an outward send, a send gate or a send record','seed','2026-12-31T00:00:00Z'),
  ('review.specialist.send-money.send-path','path:(^|[/._-])(send|sent|outbox|outbound|e?mail|sms|telegram|slack|webhook|notif|billing|invoice|payment|checkout|stripe|subscription|pricing|metered)','the diff changes a send, webhook or billing file','seed','2026-12-31T00:00:00Z'),
  ('review.specialist.send-money.ticket','ticket:(double|duplicate|twice).{0,30}(send|sent|charge|e?mail)|(send|sent|charge|e?mail).{0,30}twice|send (gate|cap|log)|billing|spend cap|metered|paid (call|send)','the ticket is about a send, a charge or a spend limit','seed','2026-12-31T00:00:00Z'),
  ('review.specialist.send-money.vendor-diff','diff:/agent-call\.sh" +"?[$a-z]|api\.(openai|anthropic|x)\.|openrouter\.ai|generateText\(|streamText\(|messages\.create|chat\.completions|composio\.|elevenlabs|deepgram|apify|firecrawl|serpapi|tavily|apollo\.io','the diff changes a paid or metered vendor call','seed','2026-12-31T00:00:00Z');
-- review-send-money: every hub rung of review-access, which ends with a rung of another
-- vendor. No model literal enters. The NOT EXISTS guards are the BH-9047 guards: a role
-- with a hub model_route_changes row is the operator's and is never put back.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'review-send-money', m.position, m.model, m.runner, 'seed', '2026-12-31T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'review-access'
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'review-send-money')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'review-send-money');
-- stage.review-send-money: the BH-2536 rule (every agent-call stage has a rung-0 stage
-- route), copied from rung 0 of stage.review-access.
INSERT OR IGNORE INTO model_routes (scope, project, role, position, model, runner, updated_by, updated_at)
  SELECT 'hub', NULL, 'stage.review-send-money', m.position, m.model, m.runner, 'seed', '2026-12-31T00:00:00Z'
  FROM model_routes m
  WHERE m.project IS NULL AND m.role = 'stage.review-access' AND m.position = 0
    AND NOT EXISTS (SELECT 1 FROM model_routes x WHERE x.project IS NULL AND x.role = 'stage.review-send-money')
    AND NOT EXISTS (SELECT 1 FROM model_route_changes c WHERE c.project IS NULL AND c.role = 'stage.review-send-money');
