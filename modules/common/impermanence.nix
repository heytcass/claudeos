# modules/common/impermanence.nix — a root filesystem that is reset every boot.
#
# OFF by default on every host. Read docs/IMPERMANENCE.md before turning it on:
# a wrong persist list loses data on a machine someone lives on, so the option
# is earned (audit quiet, VM test green, disk migrated), not switched on.
#
# What it does when enabled
#   initrd   `claudeos-impermanence-rollback` mounts the btrfs top level, sets
#            the previous ephemeral root aside as @old-roots/<timestamp>, and
#            snapshots the empty @blank into a fresh @ephemeral. Old roots are
#            pruned after `oldRoots.keepDays`, never below `oldRoots.keepAtLeast`.
#   mounts   / is @ephemeral. Every `persistDirectories` entry is a bind mount
#            from @persist (mounted at /persist), made in the initrd so state
#            is in place before stage 2 starts. Every `persistFiles` entry is
#            a symlink into /persist, written into the fresh root by the same
#            initrd service.
#   users    `users.mutableUsers` stays as it is. A fresh root has no
#            /etc/shadow, so NixOS creates every account anew each boot and
#            takes its password from `hashedPasswordFile` under /persist. A
#            path unit copies the hash back there whenever /etc/shadow changes,
#            so `passwd` keeps working.
#
# The persistent root (@) is never touched, at migration or at boot. A
# generation built with the option off (or the default entry beside a
# specialisation that has it on) still mounts @ and boots the machine exactly
# as it was. That is the rollback floor the blast-radius rule asks for, and it
# is why the ephemeral root is a subvolume of its own instead of a reset @.
#
# Persistence layer: hand-written (fileSystems bind mounts plus symlinks made
# in the initrd), not the `impermanence` or `preservation` flake. Either one
# would add an input (flake.lock, the heavy lock-gate, one more thing to keep
# current) to do what ~40 lines of `fileSystems` do here, and `impermanence`
# places files from activation scripts, which a no-activation-script init
# removes. Nothing below runs in an activation script.
#
# Scope (v1): the root subvolume only. /home (@home), /nix (@nix) and /var/log
# (@log) are separate subvolumes and stay persistent. The `persistUser*`
# options exist so the audit can already report on the home directory; they
# mount nothing yet.
#
# What works while the option is off
#   claudeos-impermanence-audit    what on / would be lost; weekly timer
#   claudeos-impermanence-migrate  one-time disk preparation, dry run by default
{
  config,
  lib,
  pkgs,
  user,
  utils,
  ...
}:

let
  cfg = config.claude-os.impermanence;
  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };

  # Subvolume names at the top level of the btrfs filesystem. disko.nix reads
  # these, so a fresh install and the initrd service cannot disagree.
  subvolumes = {
    persistentRoot = "@";
    root = "@ephemeral";
    persist = "@persist";
    blank = "@blank";
    oldRoots = "@old-roots";
  };

  readyMarker = ".impermanence-ready";
  passwordDir = "${cfg.persistRoot}/passwords";
  auditStateDir = "/var/lib/claudeos-impermanence-audit";

  dirType = lib.types.coercedTo lib.types.str (path: { inherit path; }) (
    lib.types.submodule {
      options = {
        path = lib.mkOption {
          type = lib.types.str;
          description = "Absolute path of the directory to keep.";
        };
        mode = lib.mkOption {
          type = lib.types.str;
          default = "0755";
          description = ''
            Mode for the directory when it has to be created empty in
            /persist. An existing directory is never re-moded, and ownership
            is left to the service that uses it, exactly as on a fresh install.
          '';
        };
      };
    }
  );

  sshEnabled = config.services.openssh.enable;
  nm = config.networking.networkmanager.enable;
  sopsKeyFile = if config ? sops then config.sops.age.keyFile else null;

  # The default lists are derived from what this configuration runs. Each
  # entry says what breaks, or what the owner would notice, without it.
  defaultDirectories = [
    # uid/gid allocations. Without it accounts can be renumbered and files in
    # @home and @log end up owned by the wrong user.
    "/var/lib/nixos"
    # random-seed, Persistent= timer stamps (every claudeos-* lane relies on
    # catch-up), linger, backlight, rfkill, coredumps, the timesync clock.
    "/var/lib/systemd"
    # Last-login records.
    "/var/lib/lastlog"
    # The audit below compares against its previous run.
    auditStateDir
  ]
  ++ lib.optionals nm [
    # Saved connections (VPN and wired profiles; Wi-Fi keys live with iwd).
    {
      path = "/etc/NetworkManager/system-connections";
      mode = "0700";
    }
    # secret_key (stable IPv6 addresses and DHCP client IDs), leases, seen
    # networks.
    "/var/lib/NetworkManager"
  ]
  ++ lib.optional config.networking.wireless.iwd.enable {
    # Known Wi-Fi networks and their passphrases.
    path = "/var/lib/iwd";
    mode = "0700";
  }
  ++ lib.optional config.hardware.bluetooth.enable {
    # Pairings and link keys.
    path = "/var/lib/bluetooth";
    mode = "0700";
  }
  # Pending and applied firmware update history; fwupd reads it back after
  # the reboot an update needs.
  ++ lib.optional config.services.fwupd.enable "/var/lib/fwupd"
  # Battery charge history, which the capacity and time-left estimates use.
  ++ lib.optional config.services.upower.enable "/var/lib/upower"
  # The power profile last chosen.
  ++ lib.optional config.services.power-profiles-daemon.enable "/var/lib/power-profiles-daemon"
  # Scrub status and resume position; the claudeos plugin's scrub_status tool reads it.
  ++ lib.optional config.services.btrfs.autoScrub.enable "/var/lib/btrfs"
  # regreet remembers the last user and session (hosts on the Quickshell
  # greeter keep no state).
  ++ lib.optional config.services.displayManager.regreet.enable "/var/lib/regreet";

  defaultFiles = [
    # The machine's identity: journal directory name, DHCP DUID, and what
    # systemd uses to tell a first boot from a normal one.
    "/etc/machine-id"
  ]
  # Host keys, private and public. The ed25519 key is also the sops-nix age
  # identity (sops.age.sshKeyPaths), so losing it loses every secret.
  ++ lib.optionals sshEnabled (
    lib.concatMap (key: [
      key.path
      "${key.path}.pub"
    ]) config.services.openssh.hostKeys
  )
  # A dedicated sops age key, if one is ever configured outside /home.
  ++ lib.optional (sopsKeyFile != null && !lib.hasPrefix "/home/" sopsKeyFile) sopsKeyFile;

  # Relative to the user's home. v1 mounts none of these: /home is a
  # persistent subvolume. They feed `claudeos-impermanence-audit --home`.
  defaultUserDirectories = [
    ".config/claudeos" # the system itself
    ".claude" # Claude Code: sessions, memory, settings (ring 2)
    ".config/Claude" # Claude Desktop (ring 2)
    ".config/Code" # VSCode state and Marketplace extensions (ring 2)
    ".vscode"
    ".config/google-chrome" # browser profile, PWAs
    ".config/gh" # GitHub CLI login
    ".config/sops" # personal age key
    ".ssh"
    ".local/share/keyrings" # gnome-keyring
    ".local/share/fish" # shell history
    ".local/state/claudeos" # lane state
    ".local/state/wireplumber" # audio device choices and volumes
    "Projects"
    "Documents"
    "Downloads"
    "Pictures"
    "Music"
    "Videos"
    "Desktop"
  ];
  defaultUserFiles = [ ".claude.json" ];

  # Paths the audit does not count: rebuilt from the configuration on every
  # boot or every activation, so losing them loses nothing.
  defaultIgnore = [
    # Accounts: rebuilt from the config, /var/lib/nixos and /persist/passwords.
    "/etc/passwd"
    "/etc/group"
    "/etc/shadow"
    "/etc/subuid"
    "/etc/subgid"
    "/etc/.pwd.lock"
    # Activation and systemd bookkeeping.
    "/etc/.clean"
    "/etc/NIXOS"
    "/etc/.updated"
    "/var/.updated"
    "/etc/resolv.conf"
    # Rewritten every time the ruleset loads.
    "/var/lib/nftables"
  ];

  dirs = lib.unique cfg.persistDirectories;
  dirPaths = map (d: d.path) dirs;

  listFile = name: lines: pkgs.writeText name (lib.concatMapStrings (l: l + "\n") lines);
  dirsFile = listFile "impermanence-dirs" (map (d: "${d.path}\t${d.mode}") dirs);
  filesFile = listFile "impermanence-files" cfg.persistFiles;
  ignoreFile = listFile "impermanence-audit-ignore" cfg.audit.ignore;
  userDirsFile = listFile "impermanence-user-dirs" cfg.persistUserDirectories;
  userFilesFile = listFile "impermanence-user-files" cfg.persistUserFiles;

  bindMounts = lib.listToAttrs (
    map (
      d:
      lib.nameValuePair d.path {
        device = "${cfg.persistRoot}${d.path}";
        fsType = "none";
        options = [
          "bind"
          "x-gvfs-hide"
        ];
        depends = [ cfg.persistRoot ];
        # In the initrd, so the state is there before stage 2 starts and no
        # unit ordering has to be right.
        neededForBoot = true;
      }
    ) dirs
  );

  rootDevice = config.fileSystems."/".device;

  auditBin = claudeLib.mkClaudeScriptBin {
    name = "claudeos-impermanence-audit";
    runtimeInputs = [
      pkgs.findutils
      pkgs.util-linux
    ];
    text = ''
      # Usage: claudeos-impermanence-audit [--quiet]   what on / would be lost
      #        claudeos-impermanence-audit --home      the same question for $HOME
      #        claudeos-impermanence-audit --notify    show a pending notice (user unit)
      #
      # Read-only. As root it sees everything and writes its report to
      # ${auditStateDir}; as a user it reports what it can read and says how
      # much it could not.
      mode=scan
      quiet=false
      for arg in "$@"; do
        case "$arg" in
          --quiet) quiet=true ;;
          --home) mode=home ;;
          --notify) mode=notify ;;
          -h|--help) sed -n '2,8p' "$0" | sed 's/^ *# \{0,1\}//'; exit 0 ;;
          *) echo "claudeos-impermanence-audit: unknown argument: $arg" >&2; exit 2 ;;
        esac
      done

      persist_root=${lib.escapeShellArg cfg.persistRoot}
      system_dir=${auditStateDir}
      human() { numfmt --to=iec --suffix=B "''${1:-0}"; }

      if [[ $mode == notify ]]; then
        notice="$system_dir/notice"
        seen="$STATE_DIR/impermanence-audit-notice.seen"
        [[ -s "$notice" ]] || exit 0
        cmp -s "$notice" "$seen" && exit 0
        export CLAUDEOS_LANE=impermanence-audit
        # Mark it seen only if it was actually shown; with no session to show
        # it in, the next login tries again.
        if claudeos_notify "Impermanence audit" "$(head -n 1 "$notice")"; then
          mkdir -p "$STATE_DIR"
          cp "$notice" "$seen"
        fi
        exit 0
      fi

      if [[ $mode == home ]]; then
        # Which entries in $HOME are outside the user persist list. Entries
        # that only lead to a persisted path are opened up one level at a time.
        covered() {
          local rel="$1" p
          while IFS= read -r p; do
            [[ -n "$p" ]] || continue
            [[ "$rel" == "$p" || "$rel" == "$p"/* ]] && return 0
          done < <(cat ${userDirsFile} ${userFilesFile})
          return 1
        }
        leads_to_covered() {
          local rel="$1" p
          while IFS= read -r p; do
            [[ "$p" == "$rel"/* ]] && return 0
          done < <(cat ${userDirsFile} ${userFilesFile})
          return 1
        }
        walk() {
          local dir="$1" entry rel
          for entry in "$dir"/* "$dir"/.[!.]*; do
            [[ -e "$entry" || -L "$entry" ]] || continue
            rel="''${entry#"$HOME"/}"
            if covered "$rel"; then
              continue
            elif [[ -d "$entry" && ! -L "$entry" ]] && leads_to_covered "$rel"; then
              walk "$entry"
            else
              printf '%s\t%s\n' "$(du -sxB1 "$entry" 2>/dev/null | cut -f1)" "$rel"
            fi
          done
        }
        echo "Home entries outside claude-os.impermanence.persistUserDirectories/persistUserFiles."
        echo "/home is persistent in v1; nothing here is at risk yet."
        echo
        walk "$HOME" | sort -t "$(printf '\t')" -k1,1nr | while IFS="$(printf '\t')" read -r bytes rel; do
          printf '%10s  ~/%s\n' "$(human "$bytes")" "$rel"
        done
        exit 0
      fi

      if [[ $EUID -eq 0 ]]; then
        out="''${STATE_DIRECTORY:-$system_dir}"
      else
        out="$STATE_DIR/impermanence-audit"
      fi
      umask 022
      mkdir -p "$out" || exit 1
      tmp=$(mktemp -d)
      trap 'rm -rf "$tmp"' EXIT

      boot=$(awk '/^btime/ { print $2 }' /proc/stat)

      # /etc files the configuration generates: anything that also exists
      # under /etc/static, whether it was linked or copied into place.
      find -L /etc/static -type f -printf '/etc/%P\n' 2>/dev/null > "$tmp/etc-generated"

      # State and cache directories that a loaded unit declares, for the
      # "owner" column.
      systemctl show '*.service' -p Id -p StateDirectory -p CacheDirectory 2>/dev/null \
        | awk -F= '
            $1 == "Id" { id = $2 }
            $1 == "StateDirectory" { n = split($2, d, " "); for (i = 1; i <= n; i++) { print "/var/lib/" d[i] "\t" id; print "/var/lib/private/" d[i] "\t" id } }
            $1 == "CacheDirectory" { n = split($2, d, " "); for (i = 1; i <= n; i++) { print "/var/cache/" d[i] "\t" id; print "/var/cache/private/" d[i] "\t" id } }
          ' > "$tmp/units"

      # Never descend into other filesystems (-xdev: /nix, /home, /var/log,
      # /boot, tmpfs, nested subvolumes) or into anything already persisted.
      prune=( -path /nix -o -path /home -o -path /var/log -o -path /proc -o -path /sys
              -o -path /dev -o -path /run -o -path /tmp -o -path /boot -o -path /.snapshots
              -o -path "$persist_root" )
      while IFS="$(printf '\t')" read -r dir _; do
        [[ -n "$dir" ]] && prune+=( -o -path "$dir" )
      done < ${dirsFile}

      find / -xdev \( "''${prune[@]}" \) -prune -o \( -type f -o -type l \) \
        -printf '%y\t%s\t%T@\t%u\t%l\t%p\n' > "$tmp/found" 2> "$tmp/errors"
      unreadable=$(grep -c . "$tmp/errors")

      awk -F '\t' -v boot="$boot" -v persist_root="$persist_root" \
          -v filesf=${filesFile} -v ignoref=${ignoreFile} \
          -v etcf="$tmp/etc-generated" -v out="$tmp" '
        function group(p,    a, n) {
          n = split(p, a, "/")
          if (n <= 2) return p
          if (a[2] == "var" && a[3] == "lib" && a[4] == "private" && n > 5) return "/var/lib/private/" a[5]
          if (a[2] == "var" && (a[3] == "lib" || a[3] == "cache" || a[3] == "spool" || a[3] == "db") && n > 4) return "/" a[2] "/" a[3] "/" a[4]
          if (a[2] == "var" && n == 4) return p
          if (a[2] == "root") return "/root"
          if (n == 3) return p
          return "/" a[2] "/" a[3]
        }
        BEGIN {
          while ((getline line < filesf) > 0) persisted[line] = 1
          while ((getline line < ignoref) > 0) if (line != "") ignore[line] = 1
          while ((getline line < etcf) > 0) generated[line] = 1
        }
        {
          type = $1; size = $2; mtime = $3; owner = $4; target = $5; path = $6
          if (path in persisted) next
          cls = "lose"
          for (i in ignore) if (path == i || index(path, i "/") == 1) cls = "generated"
          if (path in generated) cls = "generated"
          if (type == "l" && (target ~ /^\/nix\/store\// || target ~ /^\/etc\/static\// || target ~ /^(\.\.)?\/?run(\/|$)/ || target ~ /^\/proc\// || target ~ /^usr\// || index(target, persist_root "/") == 1)) cls = "generated"
          if (cls == "lose" && path ~ /^\/var\/(cache|tmp)\//) cls = "cache"
          count[cls]++; bytes[cls] += size
          if (cls != "lose") next
          g = group(path)
          gn[g]++; gb[g] += size
          if (mtime > boot) gc[g]++
          if (!(g in go)) go[g] = owner
        }
        END {
          for (g in gn) printf "%d\t%d\t%d\t%s\t%s\n", gb[g], gn[g], gc[g], go[g], g > (out "/groups")
          printf "%d\t%d\t%d\t%d\t%d\t%d\n", count["lose"], bytes["lose"], count["cache"], bytes["cache"], count["generated"], bytes["generated"] > (out "/totals")
        }
      ' "$tmp/found"
      touch "$tmp/groups"
      IFS="$(printf '\t')" read -r lose_n lose_b cache_n cache_b gen_n _ < "$tmp/totals"
      group_n=$(grep -c . "$tmp/groups")

      state=OFF
      [[ "$(findmnt -no SOURCE /)" == *"[/${subvolumes.root}]" ]] && state=ON

      {
        echo "ClaudeOS impermanence audit, $(date '+%Y-%m-%d %H:%M'), $(hostname). Root reset is $state."
        echo "Scanned / on its own filesystem only: not /nix, /home, /var/log, other mounts,"
        echo "or the $(grep -c . ${dirsFile}) directories and $(grep -c . ${filesFile}) files already in the persist list."
        echo
        if [[ $state == ON ]]; then
          echo "Lost at the next boot: $group_n paths, $lose_n files, $(human "$lose_b")."
        else
          echo "Would be lost at the next boot with impermanence on: $group_n paths, $lose_n files, $(human "$lose_b")."
        fi
        echo
        if [[ $group_n -gt 0 ]]; then
          printf '%10s %7s %9s  %-28s %s\n' SIZE FILES CHANGED OWNER PATH
          sort -t "$(printf '\t')" -k1,1nr "$tmp/groups" | while IFS="$(printf '\t')" read -r b n c o g; do
            unit=$(awk -F '\t' -v g="$g" '$1 == g { print $2; exit }' "$tmp/units")
            printf '%10s %7s %9s  %-28s %s\n' "$(human "$b")" "$n" "$c" "''${unit:-user:$o}" "$g"
          done
          echo
          echo "CHANGED counts files modified since this boot. OWNER is the unit that declares"
          echo "the directory as its state, or the owning user when no loaded unit does."
        fi
        echo "Not counted: $cache_n cache files ($(human "$cache_b")) under /var/cache and /var/tmp,"
        echo "and $gen_n files the configuration regenerates."
        if [[ $unreadable -gt 0 && $EUID -eq 0 ]]; then
          echo "Could not read $unreadable paths:"
          head -n 5 "$tmp/errors"
        elif [[ $unreadable -gt 0 ]]; then
          echo "Could not read $unreadable paths as $(id -un); the weekly root run sees them: $system_dir/report.txt"
        fi
        echo
        echo "Every listed path needs a decision: keep it (claude-os.impermanence.persistDirectories"
        echo "or persistFiles) or declare it disposable (claude-os.impermanence.audit.ignore)."
      } > "$out/report.txt.new"
      mv "$out/report.txt.new" "$out/report.txt"
      $quiet || cat "$out/report.txt"

      # One line, and only when the set of paths changed. Sizes and file
      # counts move every week and are not news.
      cut -f5 "$tmp/groups" | sort > "$tmp/paths"
      if [[ $EUID -eq 0 ]]; then
        if [[ ! -f "$out/paths" ]] || ! cmp -s "$tmp/paths" "$out/paths"; then
          added=$(comm -13 <(cat "$out/paths" 2>/dev/null) "$tmp/paths" | grep -c .)
          gone=$(comm -23 <(cat "$out/paths" 2>/dev/null) "$tmp/paths" | grep -c .)
          first=$(comm -13 <(cat "$out/paths" 2>/dev/null) "$tmp/paths" | head -n 3 | paste -sd ' ' -)
          {
            echo "$group_n unpersisted paths on / ($added new, $gone gone)''${first:+: $first}. Report: $out/report.txt"
            date '+%s'
          } > "$out/notice.new"
          mv "$out/notice.new" "$out/notice"
        fi
      fi
      cp "$tmp/paths" "$out/paths"
    '';
  };

  migrateBin = claudeLib.mkClaudeScriptBin {
    name = "claudeos-impermanence-migrate";
    runtimeInputs = [
      pkgs.btrfs-progs
      pkgs.rsync
      pkgs.util-linux
      pkgs.getent
    ];
    text = ''
      # Usage: claudeos-impermanence-migrate            dry run: show what would happen
      #        sudo claudeos-impermanence-migrate --apply
      #
      # Prepares a disk for claude-os.impermanence: creates ${subvolumes.persist}
      # and the empty read-only ${subvolumes.blank}, copies the persist list's
      # current contents and the login password hashes into ${subvolumes.persist},
      # checks the copy, and only then writes the ready marker the initrd
      # looks for.
      #
      # It only ever adds. It never modifies or deletes the running root, and
      # re-running it copies only what is missing or newer on this root.
      apply=false
      for arg in "$@"; do
        case "$arg" in
          --apply) apply=true ;;
          -h|--help) sed -n '2,12p' "$0" | sed 's/^ *# \{0,1\}//'; exit 0 ;;
          *) echo "claudeos-impermanence-migrate: unknown argument: $arg" >&2; exit 2 ;;
        esac
      done

      failures=0
      ok()    { printf '  ok     %s\n' "$*"; }
      would() { printf '  would  %s\n' "$*"; }
      did()   { printf '  did    %s\n' "$*"; }
      skip()  { printf '  skip   %s\n' "$*"; }
      bad()   { printf '  FAIL   %s\n' "$*"; failures=$((failures + 1)); }
      die()   { printf 'claudeos-impermanence-migrate: %s\n' "$*" >&2; exit 1; }
      tab="$(printf '\t')"

      src=$(findmnt -no SOURCE /)
      [[ "$(findmnt -no FSTYPE /)" == btrfs ]] || die "/ is not btrfs; this layout cannot be made impermanent"
      dev="''${src%%\[*}"
      sub="''${src#*\[}"
      sub="''${sub%\]}"
      case "$sub" in
        /${subvolumes.persistentRoot}) live=persistent ;;
        /${subvolumes.root}) live=ephemeral ;;
        *) die "/ is mounted from subvolume '$sub'; expected /${subvolumes.persistentRoot} (see modules/common/disko.nix)" ;;
      esac

      if $apply && [[ $EUID -ne 0 ]]; then
        die "--apply needs root: sudo claudeos-impermanence-migrate --apply"
      fi

      top=""
      cleanup() {
        if [[ -n "$top" ]]; then
          umount "$top" 2>/dev/null
          rmdir "$top" 2>/dev/null
        fi
      }
      trap cleanup EXIT
      if [[ $EUID -eq 0 ]]; then
        top=$(mktemp -d /run/claudeos-impermanence-migrate.XXXXXX)
        if $apply; then opts=subvolid=5; else opts=subvolid=5,ro; fi
        mount -t btrfs -o "$opts" "$dev" "$top" || { rmdir "$top"; top=""; die "could not mount the top level of $dev"; }
      fi

      if $apply; then
        echo "Migrating $dev for impermanence (running root: $sub)."
      else
        echo "Dry run: nothing will be changed. Re-run with: sudo claudeos-impermanence-migrate --apply"
        [[ -n "$top" ]] || echo "Not root: the top level of $dev, /etc/shadow and root-only state cannot be read, so this shows the plan only."
      fi
      persist="$top/${subvolumes.persist}"
      blank="$top/${subvolumes.blank}"

      echo
      echo "Subvolumes"
      if [[ -z "$top" ]]; then
        would "create ${subvolumes.persist} and the empty read-only ${subvolumes.blank}, unless they exist"
      else
        if btrfs subvolume show "$persist" >/dev/null 2>&1; then
          ok "${subvolumes.persist} exists"
        elif $apply; then
          if btrfs subvolume create "$persist" >/dev/null; then
            did "created ${subvolumes.persist}"
          else
            bad "could not create ${subvolumes.persist}"
          fi
        else
          would "create ${subvolumes.persist}"
        fi
        if btrfs subvolume show "$blank" >/dev/null 2>&1; then
          if [[ -n "$(ls -A "$blank")" ]]; then
            bad "${subvolumes.blank} exists but is not empty; refusing to use or change it"
          else
            ok "${subvolumes.blank} exists and is empty"
            if $apply && [[ "$(btrfs property get -ts "$blank" ro)" != "ro=true" ]]; then
              btrfs property set -ts "$blank" ro true && did "made ${subvolumes.blank} read-only"
            fi
          fi
        elif $apply; then
          if btrfs subvolume create "$blank" >/dev/null && btrfs property set -ts "$blank" ro true; then
            did "created ${subvolumes.blank} (empty, read-only)"
          else
            bad "could not create ${subvolumes.blank}"
          fi
        else
          would "create ${subvolumes.blank} (empty, read-only)"
        fi
        if [[ -d "$top/${subvolumes.oldRoots}" ]]; then
          ok "${subvolumes.oldRoots}/ exists"
        elif $apply; then
          mkdir "$top/${subvolumes.oldRoots}" && did "created ${subvolumes.oldRoots}/"
        else
          would "create ${subvolumes.oldRoots}/"
        fi
      fi

      # List what rsync would bring across, files only.
      pending() { rsync -aHAXn --numeric-ids "$@" --out-format='%n' 2>/dev/null | grep -vc '/$'; }

      echo
      echo "Directories"
      while IFS="$tab" read -r dir mode; do
        [[ -n "$dir" ]] || continue
        dst="$persist$dir"
        if [[ "$(findmnt -no SOURCE --mountpoint "$dir" 2>/dev/null)" == *"[/${subvolumes.persist}/"* ]]; then
          skip "$dir is already served from ${subvolumes.persist}"
        elif [[ -d "$dir" ]]; then
          if [[ ! -r "$dir" ]]; then
            would "copy $dir (not readable without root)"
          else
            count=$(pending --update "$dir/" "$dst/")
            if [[ -d "$dst" && "$count" -eq 0 ]]; then
              ok "$dir is up to date in ${subvolumes.persist}"
            elif $apply; then
              mkdir -p "$(dirname "$dst")"
              if rsync -aHAX --update --numeric-ids "$dir/" "$dst/"; then did "copied $dir ($count files)"; else bad "copying $dir failed"; fi
            else
              would "copy $dir ($count files missing or newer here)"
            fi
          fi
        elif [[ -n "$top" && -d "$dst" ]]; then
          ok "$dir is not on this root; ${subvolumes.persist} already has it"
        elif $apply; then
          install -d -m "$mode" "$dst" && did "created $dir empty (not on this root)"
        else
          would "create $dir empty, mode $mode (not on this root)"
        fi
      done < ${dirsFile}

      echo
      echo "Files"
      while IFS= read -r file; do
        [[ -n "$file" ]] || continue
        dst="$persist$file"
        if [[ -L "$file" && "$(readlink "$file")" == ${lib.escapeShellArg cfg.persistRoot}/* ]]; then
          skip "$file is already a link into ${cfg.persistRoot}"
        elif [[ -e "$file" ]]; then
          if [[ -n "$top" && -e "$dst" && ! "$file" -nt "$dst" ]]; then
            ok "$file is up to date in ${subvolumes.persist}"
          elif $apply; then
            mkdir -p "$(dirname "$dst")"
            if rsync -aHAX --update --numeric-ids "$file" "$dst"; then did "copied $file"; else bad "copying $file failed"; fi
          else
            would "copy $file"
          fi
        else
          skip "$file does not exist here (created on first use)"
        fi
      done < ${filesFile}

      echo
      echo "Login passwords"
      if [[ $EUID -ne 0 ]]; then
        would "copy the password hashes of: ${lib.concatStringsSep " " cfg.passwordUsers}"
      else
        for account in ${lib.escapeShellArgs cfg.passwordUsers}; do
          hash=$(getent shadow "$account" | cut -d: -f2)
          dst="$persist/passwords/$account"
          case "$hash" in
            ""|"!"*|"*"*)
              if [[ -s "$dst" ]]; then
                ok "$account: a saved hash exists (the account is locked on this root)"
              elif [[ "$account" == root ]]; then
                skip "root has no password here and stays locked (sudo is the way in)"
              else
                bad "$account has no usable password on this root; set one with passwd, then re-run"
              fi
              ;;
            *)
              if [[ -s "$dst" && "$(cat "$dst")" == "$hash" ]]; then
                ok "$account: saved hash is current"
              elif [[ -s "$dst" && -d "$top/${subvolumes.root}" ]]; then
                # Once an impermanent boot has happened, the saved hash is the
                # live one (passwd writes it back there) and this root's is
                # the stale copy. /etc/shadow's mtime cannot tell them apart:
                # activation rewrites the file on every boot.
                ok "$account: saved hash differs, but impermanence has been in use; left alone"
              elif $apply; then
                install -d -m 0700 "$persist/passwords"
                (umask 077; printf '%s\n' "$hash" > "$dst.new") && mv "$dst.new" "$dst" && did "saved the password hash of $account"
              else
                would "save the password hash of $account"
              fi
              ;;
          esac
        done
      fi

      echo
      echo "Verification"
      if [[ -z "$top" ]]; then
        skip "needs root"
      elif ! $apply && [[ ! -d "$persist" ]]; then
        skip "nothing to verify before the first --apply"
      else
        btrfs subvolume show "$persist" >/dev/null 2>&1 || bad "${subvolumes.persist} is missing"
        if btrfs subvolume show "$blank" >/dev/null 2>&1 && [[ -z "$(ls -A "$blank")" ]]; then :; else bad "${subvolumes.blank} is missing or not empty"; fi
        while IFS="$tab" read -r dir _; do
          [[ -n "$dir" ]] || continue
          [[ "$(findmnt -no SOURCE --mountpoint "$dir" 2>/dev/null)" == *"[/${subvolumes.persist}/"* ]] && continue
          if [[ -d "$dir" ]]; then
            missing=$(pending --ignore-existing "$dir/" "$persist$dir/")
            [[ "$missing" -eq 0 ]] || bad "$dir: $missing files are not in ${subvolumes.persist}"
          else
            [[ -d "$persist$dir" ]] || bad "$dir was not created in ${subvolumes.persist}"
          fi
        done < ${dirsFile}
        while IFS= read -r file; do
          [[ -n "$file" && -e "$file" && ! -L "$file" ]] || continue
          [[ -e "$persist$file" ]] || bad "$file is not in ${subvolumes.persist}"
        done < ${filesFile}
        if [[ -f /etc/machine-id && ! -L /etc/machine-id ]]; then
          cmp -s /etc/machine-id "$persist/etc/machine-id" || bad "the saved machine-id differs from this machine's"
        fi
        for account in ${lib.escapeShellArgs cfg.passwordUsers}; do
          [[ "$account" == root ]] && continue
          [[ -s "$persist/passwords/$account" ]] || bad "no saved password hash for $account: it could not log in"
        done
        if [[ $failures -eq 0 ]]; then
          ok "everything in the persist list is in ${subvolumes.persist}"
          if [[ -e "$persist/${readyMarker}" ]]; then
            ok "ready marker present: $(cat "$persist/${readyMarker}")"
          elif $apply; then
            echo "migrated $(date -u '+%Y-%m-%dT%H:%M:%SZ') from $sub" > "$persist/${readyMarker}" && did "wrote the ready marker"
          else
            would "write the ready marker"
          fi
        fi
      fi

      echo
      if [[ $failures -gt 0 ]]; then
        echo "$failures problem(s). The ready marker was not written; an impermanent boot will refuse to start."
        exit 1
      fi
      if $apply; then
        echo "Done. The running root ($sub) was not changed."
        [[ $live == persistent ]] && echo "State keeps changing on this root: run this again right before the first impermanent boot."
      fi
      exit 0
    '';
  };
in
{
  options.claude-os.impermanence = {
    enable = lib.mkEnableOption "resetting the root filesystem on every boot (read docs/IMPERMANENCE.md first)";

    persistRoot = lib.mkOption {
      type = lib.types.str;
      default = "/persist";
      description = "Where the ${subvolumes.persist} subvolume is mounted.";
    };

    persistDirectories = lib.mkOption {
      type = lib.types.listOf dirType;
      default = [ ];
      example = [
        "/var/lib/tailscale"
        {
          path = "/var/lib/secret-thing";
          mode = "0700";
        }
      ];
      description = ''
        System directories that survive a reboot, each bind-mounted from
        {option}`persistRoot`. Definitions add to the list this module
        derives from the enabled services (see `defaultDirectories` in its
        source); only `lib.mkForce` replaces it.
      '';
    };

    persistFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        System files that survive a reboot, each a symlink into
        {option}`persistRoot`. Definitions add to the module's own list
        (machine-id, the SSH host keys, a sops age key file if one is
        configured). A program that replaces the file by renaming a new one
        over it breaks the link; persist the directory instead.
      '';
    };

    persistUserDirectories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Directories in the primary user's home, relative to it, that would
        have to survive once the home directory is made impermanent too. Not
        mounted in v1: /home is a persistent subvolume. Read by
        `claudeos-impermanence-audit --home`.
      '';
    };

    persistUserFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Files in the primary user's home, as {option}`persistUserDirectories`.";
    };

    passwordUsers = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "root"
        user
      ];
      description = ''
        Accounts whose password hash is kept in {option}`persistRoot`/passwords
        and handed to NixOS as `hashedPasswordFile`. An account without a
        saved hash is locked.
      '';
    };

    snapperConfig = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "root";
      description = ''
        The snapper config that snapshots / (modules/common/snapshots.nix).
        When impermanence is on it is pointed at {option}`persistRoot`:
        snapshots of a root that is discarded anyway protect nothing, and the
        state worth a snapshot now lives there. Null leaves snapper alone.
      '';
    };

    oldRoots = {
      keepDays = lib.mkOption {
        type = lib.types.ints.positive;
        default = 14;
        description = "Days a set-aside root is kept under ${subvolumes.oldRoots}/ before it is deleted.";
      };
      keepAtLeast = lib.mkOption {
        type = lib.types.ints.positive;
        default = 3;
        description = ''
          Newest set-aside roots that are never deleted, whatever their age.
          This is what survives a wrong clock.
        '';
      };
    };

    audit = {
      enable = lib.mkEnableOption "the weekly audit of what a root reset would lose" // {
        default = true;
      };
      onCalendar = lib.mkOption {
        type = lib.types.str;
        default = "Sat 10:30";
        description = "When the audit runs (systemd calendar expression).";
      };
      ignore = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = ''
          Paths the audit does not report because nothing is lost with them,
          added to the module's own list of files NixOS regenerates.
          Adding a path here is the other way to settle an audit finding.
        '';
      };
    };

    subvolumes = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = subvolumes;
      readOnly = true;
      internal = true;
      description = "Subvolume names, for modules/common/disko.nix.";
    };
  };

  config = lib.mkMerge [
    {
      # Both commands work with the option off: that is the learning phase.
      environment.systemPackages = [
        auditBin
        migrateBin
      ];

      # The module's own lists are ordinary definitions, so a host adds to
      # them by defining the same option.
      claude-os.impermanence = {
        persistDirectories = defaultDirectories;
        persistFiles = defaultFiles;
        persistUserDirectories = defaultUserDirectories;
        persistUserFiles = defaultUserFiles;
        audit.ignore = defaultIgnore;
      };

      # The VM variants (auto-update's smoke test, `nixos-rebuild build-vm`)
      # boot a throwaway ext4 image with none of these subvolumes.
      virtualisation.vmVariant.claude-os.impermanence.enable = lib.mkVMOverride false;
    }

    (lib.mkIf cfg.audit.enable {
      # Root, because the state worth finding is root-only (/var/lib/iwd,
      # /var/lib/bluetooth, /var/lib/private). It can read and write nothing
      # else: the report is the only output, and it is world-readable.
      systemd.services.claudeos-impermanence-audit = {
        description = "List what a root reset would lose";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe auditBin} --quiet";
          StateDirectory = "claudeos-impermanence-audit";
          StateDirectoryMode = "0755";
          UMask = "0022";
          Nice = 19;
          IOSchedulingClass = "idle";
          ProtectSystem = "strict";
          # Not `true`: that hides /root, which is on the root filesystem.
          ProtectHome = "read-only";
          PrivateTmp = true;
          PrivateNetwork = true;
          NoNewPrivileges = true;
          SyslogIdentifier = "impermanence-audit";
        };
      };
      systemd.timers.claudeos-impermanence-audit = {
        description = "Weekly impermanence audit";
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.audit.onCalendar;
          Persistent = true;
          RandomizedDelaySec = "30m";
        };
      };

      # The root service cannot reach the session bus, so it leaves a notice
      # file and the user side shows it, once, through claudeos_notify.
      systemd.user.paths.claudeos-impermanence-audit-notify = {
        description = "Watch for an impermanence audit notice";
        wantedBy = [ "default.target" ];
        pathConfig.PathChanged = "${auditStateDir}/notice";
      };
      systemd.user.services.claudeos-impermanence-audit-notify = {
        description = "Show a pending impermanence audit notice";
        # Also at login, for a notice written while nobody was there to see it.
        wantedBy = [ "graphical-session.target" ];
        after = [ "graphical-session.target" ];
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${lib.getExe auditBin} --notify";
          SyslogIdentifier = "impermanence-audit";
        };
      };
    })

    (lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = config.fileSystems."/".fsType == "btrfs";
          message = "claude-os.impermanence needs a btrfs root (modules/common/disko.nix).";
        }
        {
          assertion = lib.elem "subvol=${subvolumes.root}" config.fileSystems."/".options;
          message = "claude-os.impermanence: / must be mounted from the ${subvolumes.root} subvolume, never from ${subvolumes.persistentRoot}.";
        }
        {
          assertion = config.boot.resumeDevice == "";
          message = "claude-os.impermanence resets / in the initrd, which would corrupt a resume from hibernation.";
        }
        {
          assertion = lib.all (p: lib.hasPrefix "/" p && !lib.hasPrefix "/home/" p) (
            dirPaths ++ cfg.persistFiles
          );
          message = "claude-os.impermanence: system persist paths must be absolute and outside /home (which is already persistent).";
        }
      ];

      fileSystems = bindMounts // {
        ${cfg.persistRoot}.neededForBoot = true;
      };

      boot.initrd.systemd.initrdBin = [ pkgs.btrfs-progs ];

      boot.initrd.systemd.services.claudeos-impermanence-rollback = {
        description = "Reset the root subvolume to empty";
        requiredBy = [ "sysroot.mount" ];
        before = [ "sysroot.mount" ];
        requires = [ "${utils.escapeSystemdPath rootDevice}.device" ];
        after = [ "${utils.escapeSystemdPath rootDevice}.device" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          # Once per boot. Without this the unit goes inactive, and the
          # daemon-reload after /sysroot is mounted starts it a second time,
          # renaming the root out from under the running system (caught by
          # tests/impermanence.nix).
          RemainAfterExit = true;
          StandardOutput = "journal+console";
          StandardError = "journal+console";
        };
        script = ''
          say() { echo "claudeos-impermanence: $*"; }
          # Belt and braces for the same hazard: never reset a mounted root.
          while read -r _ mountpoint _; do
            if [ "$mountpoint" = /sysroot ]; then
              say "/sysroot is already mounted; not resetting it."
              exit 0
            fi
          done < /proc/mounts
          top=/run/claudeos-impermanence
          mkdir -p "$top"
          mount -t btrfs -o subvolid=5,noatime ${lib.escapeShellArg rootDevice} "$top"
          trap 'umount "$top"' EXIT

          persist="$top/${subvolumes.persist}"
          blank="$top/${subvolumes.blank}"
          root="$top/${subvolumes.root}"
          old="$top/${subvolumes.oldRoots}"

          # The interlock. Without a migrated disk a fresh root has no
          # password, no machine identity and no host keys, so stop here,
          # loudly, having changed nothing. The previous generation still
          # boots the untouched ${subvolumes.persistentRoot}.
          if [ ! -d "$persist" ] || [ ! -d "$blank" ] || [ ! -e "$persist/${readyMarker}" ]; then
            say "this disk has not been migrated (no ${subvolumes.persist}/${readyMarker})."
            say "Nothing was changed. Boot the previous generation and run:"
            say "  sudo claudeos-impermanence-migrate --apply"
            exit 1
          fi
          if [ -n "$(ls -A "$blank")" ]; then
            say "${subvolumes.blank} is not empty; refusing to build a root from it."
            exit 1
          fi

          # Nested subvolumes (snapper's, systemd's /var/lib/machines and
          # portables) must go before their parent can.
          delete_subvolume() {
            local child
            btrfs subvolume list -o "$1" | cut -d ' ' -f 9- | while IFS= read -r child; do
              if [ -d "$top/$child" ]; then
                delete_subvolume "$top/$child"
              fi
            done
            btrfs subvolume delete "$1" > /dev/null
          }

          mkdir -p "$old"
          if [ -e "$root" ]; then
            stamp=$(date -u +%Y-%m-%dT%H-%M-%SZ)
            dest="$old/$stamp"
            n=0
            while [ -e "$dest" ]; do
              n=$((n + 1))
              dest="$old/$stamp.$n"
            done
            mv "$root" "$dest"
            say "previous root kept as ${subvolumes.oldRoots}/''${dest##*/}"
          fi
          btrfs subvolume snapshot "$blank" "$root" > /dev/null

          # Prune by the timestamp in the name. The newest ${toString cfg.oldRoots.keepAtLeast} always stay, so a
          # clock that jumped forward cannot empty the directory.
          # Best effort: a root that will not delete must never stop the boot.
          keep=${toString cfg.oldRoots.keepAtLeast}
          days=${toString cfg.oldRoots.keepDays}
          prune() {
            local cutoff name
            cutoff=$(date -u -d "@$(( $(date +%s) - days * 86400 ))" +%Y-%m-%dT%H-%M-%SZ)
            ls -1 "$old" | sort -r | tail -n "+$((keep + 1))" | while IFS= read -r name; do
              if [[ "$name" < "$cutoff" ]]; then
                delete_subvolume "$old/$name"
                say "deleted ${subvolumes.oldRoots}/$name (older than $days days)"
              fi
            done
          }
          prune || say "could not prune ${subvolumes.oldRoots}; left as it is"

          # Bind-mount sources. A missing one is created empty, which is what
          # its service would find on a fresh install.
          while IFS="$(printf '\t')" read -r dir mode; do
            [ -n "$dir" ] || continue
            if [ ! -d "$persist$dir" ]; then
              mkdir -p "$(dirname "$persist$dir")"
              mkdir -m "$mode" "$persist$dir"
            fi
          done < ${dirsFile}

          # Persisted files are symlinks in the fresh root.
          while IFS= read -r file; do
            [ -n "$file" ] || continue
            mkdir -p "$(dirname "$persist$file")" "$(dirname "$root$file")"
            ln -sfn ${lib.escapeShellArg cfg.persistRoot}"$file" "$root$file"
          done < ${filesFile}

          # systemd reads the machine id before anything in stage 2 could
          # create it, and treats a missing one as a first boot.
          if [ ! -s "$persist/etc/machine-id" ]; then
            mkdir -p "$persist/etc"
            tr -d '-' < /proc/sys/kernel/random/uuid > "$persist/etc/machine-id"
            chmod 0444 "$persist/etc/machine-id"
            say "generated a new machine-id"
          fi

          ${lib.optionalString (cfg.snapperConfig != null) ''
            # snapper needs .snapshots to be a subvolume of what it snapshots.
            if [ ! -d "$persist/.snapshots" ]; then
              btrfs subvolume create "$persist/.snapshots" > /dev/null
            fi
          ''}
        '';
      };
      # The script's inputs are store paths the initrd would not otherwise hold.
      boot.initrd.systemd.storePaths = [
        dirsFile
        filesFile
      ];

      # Passwords. /etc/shadow starts empty on every boot, so each account is
      # created fresh and takes its hash from the file. mkDefault: a host
      # that declares a password some other way keeps it.
      users.users = lib.genAttrs cfg.passwordUsers (name: {
        hashedPasswordFile = lib.mkDefault "${passwordDir}/${name}";
      });

      # ...and `passwd` writes back, so a changed password survives the reset.
      systemd.paths.claudeos-impermanence-passwd = {
        description = "Watch /etc/shadow for password changes";
        wantedBy = [ "multi-user.target" ];
        pathConfig.PathChanged = "/etc/shadow";
      };
      systemd.services.claudeos-impermanence-passwd = {
        description = "Save changed password hashes to ${passwordDir}";
        unitConfig.RequiresMountsFor = cfg.persistRoot;
        path = [ pkgs.getent ];
        serviceConfig.Type = "oneshot";
        script = ''
          umask 077
          mkdir -p ${lib.escapeShellArg passwordDir}
          for account in ${lib.escapeShellArgs cfg.passwordUsers}; do
            hash=$(getent shadow "$account" | cut -d: -f2)
            file=${lib.escapeShellArg passwordDir}/$account
            # A locked or empty entry is never written back: that would turn
            # one bad boot into a permanent lockout.
            case "$hash" in
              "" | "!"* | "*"*) continue ;;
            esac
            if [ ! -f "$file" ] || [ "$(cat "$file")" != "$hash" ]; then
              printf '%s\n' "$hash" > "$file.new"
              mv "$file.new" "$file"
              echo "saved the new password hash of $account"
            fi
          done
        '';
      };

      services.snapper.configs = lib.mkIf (cfg.snapperConfig != null) {
        ${cfg.snapperConfig}.SUBVOLUME = lib.mkForce cfg.persistRoot;
      };
    })
  ];
}
