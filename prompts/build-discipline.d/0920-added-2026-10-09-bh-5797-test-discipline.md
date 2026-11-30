applies: always
## Added 2026-10-09 (BH-5797): test discipline (41 BLOCKs)
From the 300-PR review-block analysis (295 BLOCK findings over 186 PRs, #4168 to #5787). The pre-PR gate runs scratch-closure, the determinism lint, the orphan ratchet and the fast-lints data checks before the push. A finding still red after the fix turn is a fix, not a PR.
