applies: always
## 1. System invariants (NEW — the T3 kernel; frontier-authored, never delegated)

Before any unit is cut, the plan must answer, in writing, for the whole feature:

- **State durability.** Every piece of cross-run state names its store and defends it. Default: a real table (append-only ledger with a natural unique key) for anything that dedups, watermarks, or claims. Config-JSON blobs only for operator-editable knobs — never for state the correctness of writes depends on, and never pruned against a capped or filtered query.
- **Failure ≠ success, per side effect.** For every external side effect (send, post, DND write, expiry): what is recorded on success, on failure, on not-configured — and in what order relative to the state write (claim-before-post for at-most-once, post-before-persist never without an idempotent retry story). "Stamped done without delivery" must be impossible by construction.
- **Adversarial negatives.** Any classifier or matcher that gates an irreversible or client-visible action ships with an adversarial negative list IN THE PLAN (realistic inputs that must NOT trigger), and its unit's acceptance tests must include them.
- **Neighbor interactions.** Enumerate the caps, schedulers, cron lanes, locks, and sibling agents the feature's queries and registry entries will touch (e.g. query row caps interacting with pruning; cron schedule buckets like step-catchup lanes; scheduled-send exemptions on expiry sweeps). Each gets either a spec clause in a unit or an explicit non-interaction argument.
- **Config-not-code, enumerated.** List every threshold/target the feature introduces and its AgentConfig key + default. A constant not on the list is a review finding.

