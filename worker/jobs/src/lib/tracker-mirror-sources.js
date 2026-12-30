// harness-jobs — what the hosted board must know of each tracker it can mirror
// (BH-8922). One row per adapter of bin/lib/tracker.sh that is not the board
// itself. The board code (hosted-board*.js) names no tracker: a rule that
// differs per tracker is a field here.
//
//   externalId  the ids the adapter's tracker_list and tracker_read answer
//   ownKeys     true: the id is the ticket key (KEY-12). false: the id is a
//               number, and the key is <board prefix>-<number>
//   moves       the board statuses a move can reach; null = any of them (the
//               project's status map has the last word)
//   turnKey     the settings row that names the tracker's turn field, or null
//               when the tracker has no turn (tracker_turn is rc 3)
const KEYED = /^[A-Z][A-Z0-9_]*-[1-9]\d{0,8}$/;

export const MIRROR_SOURCES = new Map([
  // An issue is only open or closed there.
  ["github-issues", { externalId: /^[1-9]\d{0,8}$/, ownKeys: false, moves: new Set(["todo", "closed"]), turnKey: null }],
  ["jira", { externalId: KEYED, ownKeys: true, moves: null, turnKey: (project) => `tracker_jira.${project}.waiting_on_field` }],
  ["linear", { externalId: KEYED, ownKeys: true, moves: null, turnKey: null }],
]);
