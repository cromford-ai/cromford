#!/bin/bash
# bin/lib/wake-class-event-starts.sh — BH-1034 wake class `event-starts` (BH-10421).
#
# ARMED BY the class flag `wake-lanes-event-starts` (`bin/jobs-client.sh
# flag-set wake-lanes-event-starts on "<why>"`), and by nothing else. Without
# that flag bin/wake-loop.sh's CLASS_ON is 0 for this class and neither hook
# below is called, so the loop behaves exactly as it did before.
# flags/wake-lanes-off beats the class flag.
#
# THE TWO MAPS. Both are `pr` rows, so the hub sees them for every fleet repo:
#   pull_request.closed            -> bin/fly-pool-tick.sh, ONE launch per
#                                     drain however many PRs closed (a closed
#                                     PR frees its pool slot; the tick fills it)
#   pull_request_review.submitted  -> BR_ONLY_PR=<owner/repo>#<n>
#                                     bin/blocked-resolver.sh <project>, the
#                                     one-PR run (BH-6000), per reviewed PR
# Every other event of a pr row, every other kind, and a key that is not all
# digits start nothing here. `.dismissed` and `.edited` reviews are not a new
# verdict, so they start nothing.
#
# HUB ONLY. Both lanes are hub lanes. Off the hub the rows are acked by the
# loop as before, and the lanes' own cron covers them.
#
# BOUNDS. The pool tick is cooled as `fly-pool-tick fleet` (WAKE_COOLDOWN_S);
# fly-pool-tick also takes its own per-project lock, so a second launch (the
# queue class can start it in the same drain) is a clean no-op. Each reviewed
# PR is cooled as `br-pr-<project>-<n> fleet`, and at most
# WAKE_REVIEW_RESOLVER_MAX resolvers start per drain (knob, default 3, 0 = none).
# A review over the cap gets one held line; the resolver's cron covers it. The
# resolver's one-PR run takes its own blocked-resolver-<p>-pr-<n>.lock.
#
# SOURCE-TIME RULE. wake-loop.sh sources this file BEFORE it defines say(),
# cooled() and launch(), so nothing here calls them at source time.
# shellcheck shell=bash

# Accumulators, initialised at source time (the loop runs under `set -u`).
WC_ES_POOL=0        # 1 when this drain saw a closed PR
WC_ES_POOL_N=0      # how many closed-PR rows
WC_ES_REVIEWS=""    # "<project>\t<owner/repo>#<n>" lines, deduped

# wc_event_starts_row <project> <kind> <key> <event> <repo> <id>
wc_event_starts_row() {
  local p="${1:-}" kind="${2:-}" key="${3:-}" ev="${4:-}" repo="${5:-}" e
  [ "$kind" = pr ] || return 0
  case "$ev" in
    pull_request.closed)
      WC_ES_POOL=1; WC_ES_POOL_N=$((WC_ES_POOL_N+1)) ;;
    pull_request_review.submitted)
      case "$key" in ''|*[!0-9]*) return 0 ;; esac
      [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 0
      case "$p" in ''|*[!A-Za-z0-9._-]*) return 0 ;; esac
      e="$p"$'\t'"$repo#$key"
      case $'\n'"$WC_ES_REVIEWS" in *$'\n'"$e"$'\n'*) return 0 ;; esac
      WC_ES_REVIEWS+="$e"$'\n' ;;
  esac
  return 0
}

# wc_event_starts_dispatch — once per non-empty drain; resets the accumulators.
wc_event_starts_dispatch() {
  local pool="$WC_ES_POOL" pool_n="$WC_ES_POOL_N" reviews="$WC_ES_REVIEWS" cap p pr n=0 held=0
  WC_ES_POOL=0; WC_ES_POOL_N=0; WC_ES_REVIEWS=""
  [ "$IS_HUB" = 1 ] || return 0
  if [ "$pool" = 1 ] && cooled fly-pool-tick fleet "$COOLDOWN"; then
    launch "event-starts" "$SELF/fly-pool-tick.sh" \
      && say "event-starts: fly-pool-tick for $pool_n closed PR(s)"
  fi
  [ -n "$reviews" ] || return 0
  cap="${WAKE_REVIEW_RESOLVER_MAX:-3}"
  case "$cap" in ''|*[!0-9]*) say "WAKE_REVIEW_RESOLVER_MAX='$cap' is not a number — using 3"; cap=3 ;; esac
  while IFS=$'\t' read -r p pr; do
    [ -n "$p" ] && [ -n "$pr" ] || continue
    if [ "$n" -ge "$cap" ]; then
      held=$((held+1))
      continue
    fi
    cooled "br-pr-$p-${pr##*#}" fleet "$COOLDOWN" || continue
    n=$((n+1))
    BR_ONLY_PR="$pr" launch "event-starts ($pr review)" "$SELF/blocked-resolver.sh" "$p"
  done <<<"$reviews"
  [ "$held" -gt 0 ] && say "event-starts: $held review(s) held, per-drain cap $cap (WAKE_REVIEW_RESOLVER_MAX); cron covers it"
  return 0
}
