## 13. A dequeued PR is acted on (BH-9557)

A PR that Mergify dequeues is owned by `bin/dequeue-watch.sh`. It acts from
its first tick (`DEQUEUE_WATCH_ACT` default 1). It does not wait for a person.

| The cause of the red | What dequeue-watch does |
|---|---|
| Not this PR (bystander, flake) | Requeues it. |
| This PR (culprit) | Starts a fix round with the failing output. |
| Not known | Requeues it alone once (the solo label, batch size 1). A second red on the same head starts a fix round. |
| Any cause, no standing verdict | Asks the lead for a verdict. |
| Fix rounds spent | Holds it for a person. |

The solo try is one per head. The conductor's batch-victim requeue
(`mc_bv_solo`, BH-9253) and dequeue-watch write and read the same
`batchvictim <slug>#<num> <head>` mark. Each action kind has a kill flag
(`DEQUEUE_WATCH_ACT_<KIND>`, default 1). With a flag at 0 the head stays
unowned, and the dequeue-watch watchdog pages it after
`DEQUEUE_WATCH_UNOWNED_MIN` minutes.
