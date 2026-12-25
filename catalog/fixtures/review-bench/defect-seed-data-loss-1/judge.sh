#!/bin/bash
# The review-bench case judge: execs the shared judge (bin/lib/review-bench-judge.sh).
# $1 = the session output. Exit 0 pass, 1 fail, 2 null. Contract: ../README.md.
here=$(cd "$(dirname "$0")" && pwd)
. "${REVIEW_BENCH_JUDGE_LIB:-$here/../../../../bin/lib/review-bench-judge.sh}" || exit 2
rb_judge "$here" "$1"; exit $?
