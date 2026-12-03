-- BH-10462: the knob rows of the daily waste lane (bin/waste-lane.sh), one
-- settings row per knob of catalog/lanes.d/waste-lane.json, read through
-- lane_env_apply waste-lane (bin/lib/lane-gate.sh). Settings rows only: no table is
-- created, so no index and no retention rule apply here.
INSERT OR IGNORE INTO settings (key,value,note,actor,updated_at) VALUES
  ('lane.waste-lane.waste_bytes_per_token','4','BH-10462: Bytes per token for the tool_result_oversize estimate; the code default is 4','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_cache_ttl_1h_s','3600','BH-10462: Seconds of idle gap after which a 1h-TTL session''s cache write counts as a rewrite; the code default is 3600','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_cache_ttl_5m_s','300','BH-10462: Seconds of idle gap after which a 5m-TTL session''s cache write counts as a rewrite; the code default is 300','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_digest_lines','3','BH-10462: Lines the DORA digest prints from state/waste/<date>.json; capped at 3 by bin/dora_waste.py; DORA_WASTE_LINES overrides it in the digest; the code default is 3','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_keep_days','90','BH-10462: Retention: state/waste/<date>.json files more than this many days before the priced day are deleted after a good write; the code default is 90','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_readonly_tools','Read+Grep+Glob+LS','BH-10462: The tool names (joined with +) a subagent may use and still count as read-only; the code default is Read+Grep+Glob+LS','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_repeat_window_s','3600','BH-10462: Seconds within which a second paid row with the same guard_fp is a repeat prompt; the code default is 3600','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_tool_result_max_kb','40','BH-10462: A tool_result block larger than this many KB counts as oversize; the code default is 40','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_top_n','3','BH-10462: Offenders kept per pattern in the JSON; the code default is 3','seed','2026-11-27T00:00:00Z'),
  ('lane.waste-lane.waste_transcript_max','2000','BH-10462: The most in-window claude sessions whose transcripts one run reads, newest first; the rest are reported as sessions_capped and the transcript patterns as incomplete; the code default is 2000','seed','2026-11-27T00:00:00Z'),
  ('conf.dora-digest.dora_waste_max_age_days','2','BH-10462: the oldest state/waste/<date>.json, in days before the digest UNTIL day, that the DORA digest still prints; the code default is 2','seed','2026-11-27T00:00:00Z');
