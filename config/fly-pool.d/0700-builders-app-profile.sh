# >>> builders App profile (BH-1578)
# WHICH GITHUB APP A MACHINE'S TOKEN IS MINTED FROM. Until 2026-09-23 every pool
# machine's token came from the hub App, so every builder clone, push and gh read
# spent the hub installation's 6,600/h — the bucket the merge lanes decide on —
# and it ran dry for an hour at a time. The builders have their own App now
# (env/github-app-builders.env, its own installation bucket), and bin/gh-token.sh
# mints from it under `--app <profile>` with its own cache.
#
# The profile is the POOL_GH_APP_PROFILE knob: registered in
# catalog/lanes.d/fly-pool.json as `required`, so lane_env_apply exports the
# settings row, or the registry default, and there is no literal here to drift.
# Empty or `hub` is today's hub App. A profile whose env file is not on this box
# falls back to the hub App — so merging this before the App was provisioned
# changed nothing — and says so in ONE line per tick. This tick's own GitHub
# reads (the default-auth block above) are hub lanes and never see the profile.
POOL_GH_APP_ARGS=()
_why=""
case "${POOL_GH_APP_PROFILE:-}" in
  ''|hub) ;;
  *[!a-z0-9-]*) _why="is not [a-z0-9-]" ;;
  *) if [ -r "$HENV/github-app-$POOL_GH_APP_PROFILE.env" ]; then POOL_GH_APP_ARGS=(--app "$POOL_GH_APP_PROFILE")
     else _why="has no $HENV/github-app-$POOL_GH_APP_PROFILE.env"; fi ;;
esac
# Logged only where a mint can happen at all: an unarmed box mints nothing, so
# it has nothing to fall back FROM.
if [ -n "$_why" ] && command -v gh_auth_armed >/dev/null 2>&1 && gh_auth_armed; then
  say "gh App profile '$POOL_GH_APP_PROFILE' $_why — pool machines mint from the hub App (env/github-app.env) this tick"
fi
unset _why
# WHICH OWNERS THE PROFILE'S APP IS INSTALLED ON (BH-1602). POOL_GH_APP_OWNERS is
# a registered, required knob (default example-org): GitHub logins, comma or space
# separated, case-insensitive, `*` for every owner. A pool project owned by anyone
# else would fail every profile mint and take bin/gh-token.sh's hub retry, which
# pages once an HOUR; here it mints from the hub App directly instead — no profile
# attempt, no retry — and pages once per profile per owner per UTC day. Empty is
# every owner, which is only an unregistered or scratch run, and today's behaviour.
if [ "${#POOL_GH_APP_ARGS[@]}" -gt 0 ] && [ -n "$POOL_SLUG" ] && [ -n "${POOL_GH_APP_OWNERS:-}" ]; then
  # read, not an unquoted expansion: a bare `*` must never glob the cwd.
  _own="${POOL_SLUG%%/*}"; _hit=0; IFS=$', \t\n' read -r -a _os <<< "$POOL_GH_APP_OWNERS"
  for _o in ${_os[@]+"${_os[@]}"}; do
    if [ "$_o" = '*' ] || [ "${_o,,}" = "${_own,,}" ]; then _hit=1; break; fi
  done
  if [ "$_hit" = 0 ]; then
    POOL_GH_APP_ARGS=()
    if command -v gh_auth_armed >/dev/null 2>&1 && gh_auth_armed; then
      say "owner '$_own' is not in POOL_GH_APP_OWNERS — pool machines mint from the hub App (env/github-app.env), not the '$POOL_GH_APP_PROFILE' App"
      # ALERTS first, then the flag (gh-quota's order): a crash in between can
      # repeat one line, never mark an undelivered page as sent. Bounded (D21).
      find "$HARNESS/flags" -maxdepth 1 -name 'alerted-gh-app-profile-owner-*' -mmin +2880 -delete 2>/dev/null
      _flag="$HARNESS/flags/alerted-gh-app-profile-owner-$POOL_GH_APP_PROFILE-${_own,,}-$(date -u +%Y%m%d)"
      if [ ! -f "$_flag" ]; then
        HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] App profile '$POOL_GH_APP_PROFILE' is not installed on owner '$_own' (POOL_GH_APP_OWNERS) — pool/$P machines spend the HUB installation bucket. Install the App on $_own and add it to lane.fly-pool.pool_gh_app_owners, or leave it and accept the hub bucket."
        touch "$_flag" 2>/dev/null
      fi
      unset _flag
    fi
  fi
  unset _own _hit _o _os
fi
# Every per-machine mint and expiry read goes through this, so the spawn swap and
# the rotation can never disagree about which App (and which cache) they asked.
pool_gh_token() { "$HARNESS/bin/gh-token.sh" ${POOL_GH_APP_ARGS[@]+"${POOL_GH_APP_ARGS[@]}"} "$@"; }
# pool_gh_answered <stderr-of-the-mint> — the App that ACTUALLY answered a mint,
# for the log line (#1590 review B2). When the profile could not mint,
# bin/gh-token.sh asked the hub App, counted it and printed one `hub-retry` line
# on stderr; that line is said here rather than thrown away, and the answer is
# `hub`, never the profile the knob asked for.
pool_gh_answered() {
  local line
  line=$(grep -m 1 'hub-retry' "$1" 2>/dev/null)
  if [ -n "$line" ]; then
    say "${line#gh-token: } — the ${POOL_GH_APP_ARGS[1]:-?} App could not mint; the hub App answered, so this machine spends the HUB bucket (ALERTS once an hour, every retry in logs/gh-rate.log)"
    printf 'hub'; return 0
  fi
  if [ "${#POOL_GH_APP_ARGS[@]}" -gt 0 ]; then printf '%s' "${POOL_GH_APP_ARGS[1]}"; else printf 'hub'; fi
}
# <<< builders App profile
