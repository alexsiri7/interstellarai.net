#!/usr/bin/env bash
# app-env.sh — the one grammar for reading a key out of archon's
# ~/.config/factory-gh-app/app.env (written only by ./setup): sourced by
# setup, archon-as-archon and gh-factory.sh so the same byte-for-byte file is
# never parsed by three independently hand-rolled regexes
# (interstellarai.net#362 review R5).
#
#   factory_app_env_get KEY <app.env    # the value of KEY from stdin, quotes
#                                       # and trailing whitespace stripped;
#                                       # empty when absent or malformed
#
# Every key this covers (FACTORY_APP_ID, _SLUG, _BOT_ID, _ENABLED) is digits,
# lower-case letters and dashes, or "1". FACTORY_APP_OWNERS is the one
# exception (space-separated logins, needs its own quoting) and stays a
# plain `source` inside factory-gh-token, a different trust boundary (archon
# reading its own file, not third-party data).

[ -n "${_FACTORY_APP_ENV_SH:-}" ] && return 0
_FACTORY_APP_ENV_SH=1

factory_app_env_get() {
    sed -nE "s/^$1=[\"']?([A-Za-z0-9-]+)[\"']?[[:space:]]*\$/\\1/p" | tail -n 1
}
