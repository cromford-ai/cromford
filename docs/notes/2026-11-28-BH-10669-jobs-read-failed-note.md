# BH-10669: alert when a lane cannot read the jobs API and continues on local state

Doc: OPERATING

Some lanes ask the jobs API "is this already claimed, capped or braked?" before
they start work. When the read fails, they continue on local state (the
fail-open contract of `bin/lib/jobs/req.sh`). That stays (decision by the operator,
2026-11-28: alert only, no stop or hold). Before this change no one was told.

## What changed

1. `bin/lib/jobs/read-note.sh` (new, not in `JC_MODULES`; callers source it
   softly). `jobs_read_check <lane> <check> <rc> <status-file>` is the one
   call-site line. It reads the `JOBS_STATUS_FILE` word that `_jobs_req` wrote:
   - rc 1 with `curl_rc=28` = `timeout`, `curl_rc=<n>` = `transport-rc<n>`,
     `not-json`, `no-secret`, `http=<n>` (not 2xx, 404 or 409) =
     `http-<n>`: a failed read. A JSON 2xx the reader could not use is an
     answer, not a failed read (no alert). One alert through `bin/alert-line.sh`
     (`--id jobs-read-failed:<lane>:<check>`) per lane, check and box in each
     window. The text names the lane, the check, the class, the box and the
     words "the lane continued on local state".
   - rc 0, 2 (404 miss), 9 (409 refusal), or rc 1 with `http=404`, `http=409`
     or `no-url`, or no status file (no request made): not a failed read, no
     alert. An answer after a noted failure writes one
     `jobs read recovered: <lane> <check>` line to `logs/jobs-client.log`.
2. The window is the settings row `jobs.read_note_window_s` (seed 3600, code
   fallback 3600). It is read from the box cache only (`_setting_cached`),
   never from the worker, because the worker just failed.
3. Markers: `state/jobs-read-failed/<lane>.<check>.<bucket>` (the dedup claim,
   written before the alert) and `<lane>.<check>.down` (the open failure).
   Retention: each new bucket deletes the other bucket files of that check.
4. A failed alert (no `bin/alert-line.sh`, or rc != 0) writes one line to
   `logs/failovers.log` and never re-alerts in the same window. Every function
   returns 0, so no lane decision changes.
5. `bin/lib/jobs/req.sh` (`_jobs_req` and `_jobs_req_file`): a 2xx answer whose
   body is not empty and does not start like JSON (`{ [ " - 0-9 t f n`, after
   leading whitespace) is rc 1, status word `not-json`, one `jobs-client.log`
   line. A `format=csv` path is not checked. 404 (rc 2) and 409 (rc 9) do not
   change.

## Call sites (the ticket's table, verified)

| Lane | Check | Where | On a failed read (unchanged) |
|---|---|---|---|
| run-build | `job_open` | `bin/lib/rb/gates.sh`, the `if command -v job_open` block | `JOB_ID=""`, the build continues |
| triage | `triage_gate_ledger` | `bin/triage-gate.sh` step 5 | `RUN no-gate-state` |
| triage | `board_fingerprint` | `bin/triage-gate.sh` steps 5 and 6 | `RUN gate-fetch-failed` |
| alert-triage | `alert_claim` | `bin/alert-triage.sh`, the dispatch claim | per-box local quarantine path |
| alert-triage | `alert_families` | `bin/alert-triage.sh`, the 6h brake | `brake_warn families-read` |
| alert-triage | `family_brake` | `bin/alert-triage.sh`, the 6h brake | `brake_warn family-brake-read` |
| lead-review | `review_cap` | `bin/lead-review.sh`, cap-reached block (libs.d fragment `202611281405-bh-10669-jobs-read-note.sh`) | "not capped" |

Corrections to the ticket's table: the transport function is `_jobs_req` (the
ticket's lines 236-243 are `_jobs_req_file`; both have the check).
`RUN gate-fetch-failed` comes from the board read (GitHub REST or the tracker),
not from the jobs API; it has its own check `board_fingerprint` with class
`fetch-failed`. `rp_d1_hold_or_fallback` in `bin/review-prs.sh` was not
extracted: it holds paid reviews, and this ticket forbids a hold.

## Item 3 callers (a 2xx non-JSON body is now rc 1)

- Worker routes that answer a 2xx without JSON: the two CSV exports
  (`worker/jobs/src/routes/jobs.js:85`, `lane-runs-metrics.js:227`, through
  `csvResponse`, only with `format=csv`; no shell caller asks for CSV) and the
  empty 204 of `lane-runs.js:418,439`. Neither is checked. Every other route
  answers through `JSON.stringify`.
- Shell callers that already read a 2xx non-JSON body as a failure and now get
  rc 1 one step earlier (same decision): `_alerts_list_resp`
  (`bin/lib/jobs/alerts.sh`), the brake, spool and family-script readers, the
  lead-pr fence and the responder-handled reader. Their suites feed HTML on a
  200 and pass unchanged: `medic-brake-db.bh-2316`, `alert-family-scripts.bh-2544`,
  `alert-state-rows.bh-7802`, `lead-pr-fence.bh-1558`, `triage-brake-db.bh-2316`,
  `triage-spool-db.bh-2316`, `responder-handled-db.bh-2346`.
