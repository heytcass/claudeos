{ lib, ... }:

let
  defaultLocale = "en_US.UTF-8";
in
{
  # Timezone
  time.timeZone = lib.mkDefault "America/New_York";

  # Time sync: ntpd-rs (memory-safe Rust NTP client, 2026-12-06) in place of
  # systemd-timesyncd. Enabling the module turns timesyncd off and points
  # timedated at ntpd-rs.service, so `timedatectl` still reports and toggles
  # NTP. Sources stay the networking.timeServers pool default. Nothing in this
  # config orders against time-sync.target (checked by evaluating every
  # system unit's After/Wants/Requires), which matters because ntpd-rs, unlike
  # timesyncd, ships no wait-for-sync unit to hold that target back.
  # Fails loudly and locally: `systemctl status ntpd-rs`, `ntp-ctl status`.
  services.ntpd-rs = {
    enable = true;
    # ntpd-rs logs at WARN every time a pool name fails to resolve and
    # retries each of the four pools about once a second: four journal lines
    # a second for as long as tests/rust-foundation.nix (a VM with no DNS)
    # was up at the module's default "warn". An awake, offline laptop would
    # do the same, so log errors only. The cost is ntpd-rs's other warnings;
    # `ntp-ctl status` still shows whether it is synchronized.
    settings.observability.log-level = "error";
  };

  # Internationalization
  i18n.defaultLocale = defaultLocale;

  i18n.extraLocaleSettings = lib.genAttrs [
    "LC_ADDRESS"
    "LC_IDENTIFICATION"
    "LC_MEASUREMENT"
    "LC_MONETARY"
    "LC_NAME"
    "LC_NUMERIC"
    "LC_PAPER"
    "LC_TELEPHONE"
    "LC_TIME"
  ] (_: defaultLocale);

  # Console keymap (TTY). The graphical layers get Colemak elsewhere: the
  # Hyprland session via its input config (home/hyprland.nix) and the regreet
  # greeter via XKB_DEFAULT_* pam_env vars (modules/desktop/hyprland.nix).
  # The old GDM-greeter services.xserver.xkb workaround died with GNOME
  # (Phase 3, 2026-07-12).
  console = {
    font = "Lat2-Terminus16";
    keyMap = "colemak";
  };
}
