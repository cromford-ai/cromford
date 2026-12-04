-- ── BH-11369 C0: the DORA digest's terms block, its knobs ──────────────────
-- conf.dora-digest.dora_terms_days: the days of each of the terms block's two
-- windows, this week against the week before (bin/dora-digest.sh fallback 7).
-- conf.dora-digest.dora_terms_price_date: the date whose model prices give the
-- second USD per PR (fallback 2026-11-16, the day before the 2026-11-17 model
-- refresh). conf.dora-digest.dora_terms_max_rows: project lines in the message
-- (fallback 5). bin/dora-digest.sh reads them through conf_rows as
-- DORA_TERMS_DAYS / DORA_TERMS_PRICE_DATE / DORA_TERMS_MAX_ROWS.
-- No table: settings rows only, so no index and no retention rule apply.
-- INSERT OR IGNORE: an operator's row survives a re-apply.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('conf.dora-digest.dora_terms_days','7','BH-11369: days of each terms block window (this week vs the week before); a positive integer, fallback 7','seed','2026-12-03T15:21:00Z'),
  ('conf.dora-digest.dora_terms_price_date','2026-11-16','BH-11369: date whose model prices give the constant-price USD per PR; YYYY-MM-DD, else that figure is n/a','seed','2026-12-03T15:21:00Z'),
  ('conf.dora-digest.dora_terms_max_rows','5','BH-11369: project lines of the terms block in the digest message; the json holds every project; fallback 5','seed','2026-12-03T15:21:00Z');
