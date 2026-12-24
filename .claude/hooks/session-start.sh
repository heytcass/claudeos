#!/usr/bin/env bash
# SessionStart hook: tells a session in this repo which checkout it is in.
# (Host, generation and failed services come from the claudeos plugin, for
# every session on the machine: plugin/session/machine.ts.)
# stdout is injected as session context.

# Sessions share nothing but the repo: in the shared checkout (git-dir ==
# common-dir) every edit and commit collides with other sessions and the
# deploy path, and shared-checkout-guard.sh will deny them. Say so up front.
gd=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null)
if [ -n "$gd" ] && [ "$gd" = "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" ]; then
  echo "SHARED CHECKOUT: this session is in $(git rev-parse --show-toplevel), which other sessions and the deploy path share. Read and diagnose freely; before editing anything, move into your own worktree (EnterWorktree). Finish worktree work with claudeos-land."
else
  echo "Worktree session: when the work is verified, finish with claudeos-land (validate, merge, deploy, clean up)."
fi
exit 0
