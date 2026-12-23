# home/claude-plugin.nix — installs the claudeos Claude plugin by linking it.
#
# The plugin (plugin/ at the repo root) is ClaudeOS's Claude-facing layer:
# the tools, hooks, skills and panels that reach Claude inside every session.
# It is ring 2 (docs/PHILOSOPHY.md, "The two-ring rule"): it changes weekly,
# and a change to it must not cost a rebuild. So Nix does not build or copy
# it. This module only makes one link, from the folder Claude Code auto-loads
# plugins from (~/.claude/skills/<name>) to the plugin folder in the shared
# checkout. Claude Code reads the files in place and reloads them when they
# change, so whatever main holds is what the next session runs.
#
# The link deliberately points at the live checkout and not at the store
# (mkOutOfStoreSymlink): a store path would freeze the plugin at the last
# rebuild, which is the coupling this split removes.
#
# What stays Nix's job for the plugin: this link, and putting the commands
# its tools call on PATH (hyprctl, qs, btrfs, snapper, nmcli,
# claudeos-spotlight, claudeos-pick, ...), each from the module that owns it.
{ config, ... }:

{
  home.file.".claude/skills/claudeos".source =
    config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.config/claudeos/plugin";
}
