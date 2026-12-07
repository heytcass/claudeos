{
  lib,
  pkgs,
  user,
  ...
}:

{
  # Define user account
  users.users.${user} = {
    isNormalUser = true;
    description = "Tom";
    extraGroups = [
      "wheel" # sudo
      "networkmanager" # network management
      "video" # video devices
      "audio" # audio devices
      "dialout" # serial devices
      "kvm" # auto-update VM smoke-test gate boots QEMU from a user unit
    ];

    # Fish as default shell
    shell = pkgs.fish;

    # Keep the user manager (and every claudeos-* user timer) running with no
    # login session — the overnight automation lane must not depend on being
    # logged in ("absence is the resource", PHILOSOPHY.md). Suspend still
    # pauses timers; Persistent=true catches those up at wake.
    linger = true;

    # SSH public keys for passwordless login
    openssh.authorizedKeys.keys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFqJcKOf70muwJzsxYzNf988D7uJty0rtS7cCquQWBsl tom@ubuntu-dev"
      # gti (Ubuntu era) — used to drive transporter installs/admin remotely
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGUt1Q2bElRhISBmkOz3iR4wkW4I7yFFTd3x0qLQTBhb gti-claudeos-install"
      # transporter — declarative cross-host access (seeded into gti's
      # ~/.ssh/authorized_keys during its 2026-07-17 install; tracked here now)
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC2ymFZpbiPjS7gcbJIf3DmHK1KLbCjqGVXRuKP3joXo tom@transporter"
    ];
  };

  # userborn: the Rust replacement for the Perl update-users-groups.pl
  # activation script (2026-12-06). It runs as userborn.service before
  # sysinit.target rather than inside activation, and sops-nix follows it
  # automatically: sops.useSystemdActivation defaults to true under userborn,
  # so secrets install from sops-install-secrets.service (ordered after
  # userborn, before sysinit) and no longer from an activation script.
  #
  # What keeps the login path intact: no password is declared anywhere in this
  # repo (users.mutableUsers stays at its default, true; the hash lives only in
  # /etc/shadow, set with `passwd`), and userborn never rewrites an existing
  # shadow entry unless the config declares a password. The one-shot
  # userborn-import-legacy.service carries the Perl script's uid/gid/subuid
  # allocations across. tests/rust-foundation.nix plays the whole migration
  # (Perl generation with an imperative password, live switch, cold boot,
  # rollback) and requires the shadow line, uid and groups to be unchanged.
  #
  # A FRESH install is the one place this bites: nixos-install runs activation
  # scripts but not systemd units, so the account does not exist in /mnt until
  # userborn has run there. install-with-disko.sh runs it in the chroot before
  # asking for a password; done by hand, `passwd` fails with "user does not
  # exist" and the first boot creates a locked account.
  services.userborn.enable = true;

  # Enable fish system-wide
  programs.fish.enable = true;

  # sudo-rs: memory-safe Rust sudo (what Ubuntu ships by default now).
  # Same wheel semantics; the original sudo is disabled in its favor.
  security.sudo.enable = false;
  security.sudo-rs = {
    enable = true;
    wheelNeedsPassword = lib.mkDefault true;
  };
}
