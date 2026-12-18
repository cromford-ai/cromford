# owner: BH-10210.5
# shellcheck shell=bash
# bin/lib/review-bench-post.sh — the review-bench results POST seam (BH-10223, BH-10210.0).
#
# PLACEHOLDER THAT WORKS: posts nothing and returns 0. BH-10210.5 replaces the
# body with the POST to the jobs worker and keeps the signature; its non-zero rc
# becomes bin/review-bench.sh's rc. Sourced; functions only.

# rb_post_results <state-file> — no-op here; the result stays box-local.
rb_post_results() {
  return 0
}
