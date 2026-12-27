# BH-11901: hosted board members have no access to internal comments

Doc: HOSTED-BOARD-MEMBERS, HOSTED-BOARD

## Cause

BH-8920 gave people a session on a hosted board. The comment routes did not look
at who the caller was. `POST tickets/<id>/comments` checked only the type of
`isInternal`, and `GET tickets/<id>` returned every comment. So a member could
write an internal comment, and a viewer could read one. An invite also accepted
the display name `System` or `Harness`, which `bin/triage-gate.sh` reads as the
harness's own write.

## Change

- A member session that posts `isInternal: true` gets 400 `isInternal`. No row is written.
- A member session gets public comments only. `commentCount` leaves out internal
  comments in the ticket, list, move, turn and assign answers. The list, move,
  turn and assign answers cost a member one more statement (`HIDDEN_COUNT_SQL`,
  one for the whole page). A token costs none.
- An invite with the display name `System`, `Harness` or `System Harness` (any
  case and spacing) gets 400 `displayName`, before any row or mail. The members
  screen says "This display name is too long or reserved. Use another name."
- The lane token and the operator token do not change.

No schema change and no knob: this is an access rule. A member row that already
has a reserved name keeps it.
