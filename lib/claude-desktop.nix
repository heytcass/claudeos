# The Claude Desktop package as this system runs it. Both consumers — the
# supervised session service (home/claude-desktop.nix) and the PATH/launcher
# entry (modules/apps/claude.nix) — import this, so the flags can't drift
# between the copy systemd starts and the copy Super+C or the app grid opens.
{ inputs, pkgs }:

inputs.claude-desktop-linux.packages.${pkgs.stdenv.hostPlatform.system}.claude-desktop.override {
  # Chromium picks its secret store from XDG_CURRENT_DESKTOP and only knows
  # GNOME- and KDE-family names. "Hyprland" is neither, so without this it
  # falls back to the unencrypted basic_text store even though gnome-keyring
  # owns org.freedesktop.secrets (services.gnome.gnome-keyring, unlocked by
  # PAM at the greeter). The app then warns that SSH passwords and
  # environment variables aren't saved and extension secrets aren't
  # encrypted. Checked 2026-12-11 with a bare Electron app in this session:
  # safeStorage reports basic_text without the flag, gnome_libsecret with it.
  commandLineArgs = "--password-store=gnome-libsecret";
}
