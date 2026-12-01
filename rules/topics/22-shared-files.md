stages: plan execute fix review lead-review

## Shared pages and lists (BH-10004)

SHARED PAGES AND LISTS (iron law, BH-10004, 2026-11-30). Documentation and static lists must not clash between parallel PRs. A change adds a new file in a folder. It does not edit a shared page or a shared list. Lesson: on project-3 on 2026-11-24, 4 PRs left the merge queue in one afternoon because they added lines to the same shared files. Each conflict costs one more full test run.
1. A shared reference page (API reference, database reference, verification map, index) is a folder with one file per route group, table, screen or ticket. Examples: `docs/api/<route-group>.md`, `docs/database/<Table>.md`, `docs/recent-changes.d/<date>-<KEY>.md`.
2. A PR writes only the files of its own subject: exactly one file per subject, and no extra notes file.
3. A script generates the one-page view (`docs/API.md`, `docs/DATABASE.md`). CI fails a hand edit.
4. A static list that many PRs change (test allow-lists and manifests, cron lists, public-route lists, screen registries, seed lists) is one small file per entry in a folder, if the tool allows it. If a tool needs one file (`vercel.json`), generate that file.
5. Until a project has the folder, add one line at most to a shared page or list, in its sorted place and not at the end of the file.
6. After a merge that resolved a conflict in a list or a page, read the result. Make sure that the lines of both sides are present.
7. A hot file is a file that more than 1 in 5 merged PRs changed in the last 14 days. `bin/hot-files.sh -C <repo>` lists them.
- PLAN: a plan that names a shared page or list gives the reason in `## Shared files`, or uses the folder.
- REVIEW, a `[NOTE]`: a diff that adds lines at the end of a shared page or list when its folder exists; a new single-file list that every build edits. A merge result that lost the lines of one side is `[BLOCK data-loss]`.
