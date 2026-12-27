# Hosted board members and roles (BH-8920)

Wave 3 of BH-7913. A hosted product board (see [HOSTED-BOARD.md](HOSTED-BOARD.md))
gets people: an owner invites a person by email, the person accepts a signed
link, and every request is checked against the person's role.

## Routes

All routes are rows of the `hosted-board` OPEN family on harness-jobs, under
`/api/hosted-board/<project>/`. They are in
`worker/jobs/src/routes/hosted-board-members.js`, spread before the family's
catch-all row in `worker/jobs/src/routes/hosted-board.js`.

| Method | Path | Credential | Role action |
|---|---|---|---|
| GET | `me` | token or `hbm` cookie | read |
| GET | `members` | token or `hbm` cookie | members.read |
| POST | `members/invite` `{email, displayName, role}` | token or `hbm` cookie | members.manage |
| POST | `members/<id>/role` `{role}` | token or `hbm` cookie | members.manage |
| POST | `members/<id>/revoke` | token or `hbm` cookie | members.manage |
| POST | `invites/accept` `{token}` | none (the signed token) | none |
| POST | `session/sign-out` | `hbm` cookie | none |
| POST | `test-session` `{memberId}` | test only, see below | none |

Answers:

- 401 `{"error":"unauthorized"}`: no credential opens the path project.
- 403 `{"error":"forbidden","role":"<role>","need":"<action>"}`: the role may not do the action. The check runs before the body is read and before any write.
- Invite: 201. 409 `invite_pending` (a live invite for the same email and role, no mail sent; another role supersedes the old invite) or `already_member`. 400 `email`, `role` or `displayName` (blank, too long, or reserved: `System`, `Harness` and `System Harness`, in any case and spacing, because the lanes read those names as the harness). A revoked member is re-activated with the new role.
- Accept: 200 and `Set-Cookie: hbm=...`. 400 `invite` (bad signature, other project, malformed). 410 `expired`, `used`, `superseded` or `revoked`.
- `GET members` answers `{members, truncated}`. Each row has a status: `active`, `invited`, `invite_expired` or `revoked`.

## Roles

One table, `ROLE_RULES` in `worker/jobs/src/lib/hosted-board.js`. The operator
token acts as `owner` on every project. `system` is the lane token of wave 1.
No request can set the role `system`.

| Action | Routes | owner | member | viewer | system |
|---|---|---|---|---|---|
| read | GET boards, tickets list, ticket, me | yes | yes | yes | yes |
| create | POST boards/<b>/tickets | yes | yes | no | yes |
| comment | POST tickets/<id>/comments | yes | yes | no | yes |
| turn | POST tickets/<id>/turn | yes | yes | no | yes |
| move | POST tickets/<id>/move | yes | no | no | yes |
| assign | POST tickets/<id>/assign | yes | no | no | yes |
| members.read | GET members | yes | yes | yes | no |
| members.manage | invite, role, revoke | yes | no | no | no |

A role string that is not in the table (for example `"Owner"`) is refused.

## Internal comments

An internal comment (`isInternal: true`) is for the tokens only. No member role
writes, sees or counts one, owner included. The rule is `seesInternal` in
`worker/jobs/src/lib/hosted-board.js`.

| Request | `hbm` cookie (owner, member, viewer) | lane or operator token |
|---|---|---|
| POST comment with `isInternal: true` | 400 `{"error":"isInternal"}`, no row (a viewer gets the 403 first) | 201 |
| GET ticket | public comments only; `commentCount` counts those | every comment |
| GET tickets list, and the move, turn and assign answers | `commentCount` counts public comments only | the full count |

An internal comment still moves `updatedAt` and `lastActivityAt`, so a member can
see that a ticket changed, but not why.

## Credentials

- Order: `Authorization: Bearer` first (the wave-1 token path, unchanged). A bearer that fails answers 401. It never falls back to the cookie.
- With no bearer: the `hbm` cookie. Its sha256 is read with one statement (`MEMBER_SESSION_SQL`), bound to the path project. A session of project A on project B is 401.
- Cookie: `hbm=<32 random bytes, hex>; Path=/api/hosted-board/<project>; HttpOnly; Secure; SameSite=Lax; Max-Age=<member_session_days * 86400>`. Sign-out and revoke set `revoked_at`, and sign-out clears the cookie with `Max-Age=0` on the same path. The path is per project, so one browser stays signed in to several boards at once.
- A role change applies on the member's next request. A revoke ends every session and every pending invite of that member at once.

## Invite token

- Shape: `v1.<inviteId>.<expiresEpoch>.<sig>`. `sig` is base64url HMAC-SHA256 over `v1.<project>.<inviteId>.<expiresEpoch>`.
- Key: HMAC-SHA256(`HARNESS_SECRET`, `"hosted-board-invite-v1"`). A rotation of `HARNESS_SECRET` voids every pending invite (400).
- The token is never stored. The invite row holds the id and the expiry.
- Link: `<hosted_board.console_origin>/board/<project>/accept#invite=<token>`. The fragment is not sent to a server, so the token is in no access log.
- Single use: the accept batch claims the invite row. Two accepts in a race give one 200 and one 410.

## Mail

- `worker/jobs/src/lib/mail-seam.js` is the only worker file that calls the mail vendor (Resend).
- The member row and the invite row are written first. Then the mail is sent. Then `mail_status` (`sent`, `failed` or `not-configured`) is written to the invite row.
- When the mail is not `sent`, the 201 answer carries `inviteUrl`. The owner copies the link from the members screen.
- Dedup before the spend: a live pending invite with the same role answers 409 and sends no mail. The vendor `Idempotency-Key` is the invite id.
- Test mode (`MAIL_SEAM_MODE=fake`): a local outbox, 0 network calls, and a throw on a method that is not implemented.
- Contract suite (the real vendor, on main and nightly only): `tests/contract/hosted-board-mail.bh-8920.contract-test.sh`. With no `RESEND_API_KEY` it prints `SKIP vendor: RESEND_API_KEY is not set` and exits 0.

## Test-only session route

`POST /api/hosted-board/<p>/test-session {memberId}` opens a session for a live
member, so a test signs in without the mail. It answers only when ALL three hold:

1. `HOSTED_BOARD_TEST_SESSION` is `1`.
2. `HARNESS_ENV` is set and is not `production`. An unset `HARNESS_ENV` counts as production.
3. The header `x-hosted-board-test-secret` equals a non-empty `HOSTED_BOARD_TEST_SECRET`.

In every other case it answers the catch-all body:
404 `{"error":"unknown endpoint","worker":"harness-jobs"}`. Tests T1-T6 in
`worker/jobs/test/hosted-board-members.bh-8920.test.js` prove each case.

## Console

- Proxy: `console-ui/functions/api/hosted-board/[[path]].js` (cookie and same-origin helpers in `console-ui/functions/_lib/hosted-board-proxy.js`). The browser never holds a jobs-worker credential.
  - A `dash` cookie that the console probe accepts: the operator. Upstream gets `Authorization: Bearer <HOSTED_BOARD_OPERATOR_TOKEN>`. With the env var not set: 503 that names it.
  - Else an `hbm` cookie: it goes upstream as is.
  - A `dashqa` write is 403. A member or anonymous write from a foreign origin is 403.
- Members screen: `/board/<project>/members`, from the `BOARD MEMBERS` button on `/p/<project>`. A sortable table, an invite form, a role select and a REVOKE button with an in-app confirm. A viewer sees the table read only.
- Accept page: `/board/<project>/accept#invite=<token>`. It renders outside the console shell, because an invited person has no `dash` cookie. It removes the token from the address bar and posts it once.
- Member shell: `console-ui/src/screens/board/member-shell.js`. A page load on `/board/<project>`, `/board/<project>/members` or `/t/<KEY>?project=<project>` reads `me` once. A member gets these pages in a small shell with no operator call. Any other answer gives the operator console.
- A role refusal (403 `forbidden`) shows "Your role (<role>) cannot do this." next to the control. It does not lock the page.
- A member who lost the sign-in needs a new invite. A second invite of an active member answers 409 `already_member`, so the owner revokes the member first, then invites again. The invite form says so.

## Knobs (settings rows, each with a code fallback)

| Row | Fallback | Use |
|---|---|---|
| `hosted_board.invite_expiry_days` | 7 | Days an invite link is valid. |
| `hosted_board.member_session_days` | 30 | Days an `hbm` session lasts. |
| `hosted_board.members_page_max` | 500 | Rows one `GET members` answers; more sets `truncated`. |
| `hosted_board.display_name_max_chars` | 120 | Longest display name. |
| `hosted_board.mail_timeout_ms` | 10000 | Time limit of the vendor call. |
| `hosted_board.mail_from` | empty | Sender address. Empty means no mail is sent. |
| `hosted_board.console_origin` | `https://console.example.pages.dev` | Origin of the accept link. |
| `retention.hosted_board_sessions.days` | 30 | Days after `expires_at` a session row is kept. |
| `retention.hosted_board_invites.days` | 30 | Days after `created_at` an invite row is kept. |

## Where it lives

- Schema: `worker/jobs/schema.d/202612270406-bh-8920-hosted-board-members.sql` (`hosted_board_members`, `hosted_board_sessions`, `hosted_board_invites`, their indexes and the seed rows).
- Retention: `worker/jobs/src/routes/retention.d/bh-8920-hosted-board-members.js`, on the hourly `bin/d1-retention.sh` lane. `retention.dry_run` applies. Member rows have no rule: they are revoked, never deleted.
- Tests: `worker/jobs/test/hosted-board-members.bh-8920.test.js`, `hosted-board-rbac.bh-8920.test.js`, `hosted-board-members-explain.bh-8920.test.js`, `console-ui/tests/hosted-board-proxy.bh-8920.test.js`, `console-ui/tests/board-members.bh-8920.test.js`, `console-ui/tests/board-member-session.bh-8920.test.js`.

## Go-live steps

1. On the Pages project, set `HOSTED_BOARD_OPERATOR_TOKEN` (from `bin/jobs-client.sh hosted-board-token issue --operator`), in production and preview.
2. Optional: on the jobs worker, set the secret `RESEND_API_KEY` and the settings row `hosted_board.mail_from`. Without them, an invite answers `inviteUrl`.
3. Do NOT set `HOSTED_BOARD_TEST_SESSION`, `HOSTED_BOARD_TEST_SECRET` or `HARNESS_ENV` on the production worker.
4. The schema applies through `bin/harness-sync.sh` on deploy. There is no hand step.
