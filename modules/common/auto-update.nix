# modules/common/auto-update.nix — Weekly unattended NixOS flake updates with Claude review.
#
# Flow: nix flake update → build test → VM smoke-test gate → Claude-reviewed
# changelog → commit & push → nixos-rebuild boot (autoApply) → notify
#
# autoApply stages with `boot`, never `switch`. A live switch changes the
# closure under a running graphical session: long-lived processes keep their
# old /nix/store paths mapped while anything spawned afterwards gets the new
# ones. That split-brain wedged hyprlock on gti 2026-08-15 (see
# docs/known-issues.md). Staging means the closure only ever changes across a
# reboot, where nothing has stale paths mapped.
#
# The VM gate is what makes autoApply safe: the freshly built generation is
# booted headless in a throwaway QEMU VM (config.system.build.vm with a
# vmVariant that strips hardware-specific config) and must reach
# multi-user.target with zero failed units and display-manager.service active before the
# update may be committed, pushed, or applied. No usable /dev/kvm → the gate
# is skipped and the run degrades to the old build-only behavior (commit and
# push, never switch).
#
# The gate also verifies the *contents* of the generated hyprland.conf, which
# nix eval cannot do — see the claudeos-vm-smoke script below.
#
# On a build failure: Claude diagnoses the error, flake.lock is reverted, the
# user is notified. On a red VM run: flake.lock is reverted, the failing unit
# list is sent via notify-send, the VM serial log (including per-unit journal
# excerpts) is echoed into this unit's own journal, and the script exits
# non-zero — which fires OnFailure=claude-heal@claudeos-auto-update
# (modules/common/self-heal.nix), handing the excerpt to the self-heal agent.
{
  lib,
  config,
  pkgs,
  user,
  ...
}:

let
  cfg = config.claude-os.autoUpdate;

  # The generated Hyprland config and the Hyprland that will read it. Both come
  # from the *outer* config — i.e. the generation the VM is about to boot — so
  # the gate verifies the config that is actually shipping. Guarded with
  # attrByPath so a host that doesn't run Hyprland simply skips the check
  # rather than failing to evaluate.
  #
  # Both filenames are probed because home-manager emits exactly one of them,
  # chosen by `configType`: hyprland.lua under "lua", hyprland.conf under
  # "hyprlang". Probing only one would make this whole check evaporate silently
  # on a format flip — the check would still "pass", having verified nothing.
  # That is the PR #29 silent-revert failure mode, so the assert below turns it
  # into a build error instead.
  hmUser = config.home-manager.users.${user} or { };
  hyprCfgFile =
    let
      f = n: lib.attrByPath [ "xdg" "configFile" n "source" ] null hmUser;
    in
    if f "hypr/hyprland.lua" != null then f "hypr/hyprland.lua" else f "hypr/hyprland.conf";
  hyprEnabled = lib.attrByPath [ "wayland" "windowManager" "hyprland" "enable" ] false hmUser;
  hyprPkg = lib.attrByPath [
    "wayland"
    "windowManager"
    "hyprland"
    "package"
  ] null hmUser;
  # If Hyprland is enabled we MUST have found a config to verify. Failing loudly
  # here beats a gate that quietly checks nothing.
  canVerifyHypr =
    assert hyprEnabled -> (hyprCfgFile != null && hyprPkg != null);
    hyprCfgFile != null && hyprPkg != null;

  claudeLib = import ../../lib/claude-script.nix { inherit pkgs lib; };

  updateScript = claudeLib.mkClaudeScript {
    name = "claudeos-auto-update";
    runtimeInputs = [
      pkgs.nix
      pkgs.diffutils
      pkgs.curl
      pkgs.check-jsonschema # validator for the bar card (claudeos_lane_card)
    ];
    text = ''
      HOST=$(hostname) || exit 1

      cd "$CLAUDEOS_DIR" || exit 1

      CLAUDEOS_LANE=auto-update

      # Persistent=true on the timer fires a missed weekly run immediately on
      # next boot, which can race the network coming up. Shared helper lives in
      # lib/claude-script.nix and carries the full explanation; 300s here
      # because an update that starts without git remotes is a wasted week.
      claudeos_wait_for_network 300 || true

      # Durable run breadcrumbs — a dead updater must be visible days later
      # (morning brief + health check read these), not just in a vanished
      # notification. last-update is only stamped on a fully successful run.
      mkdir -p "$STATE_DIR"
      date -Iseconds > "$STATE_DIR/last-update-attempt"

      claudeos_export_gh_token

      # The night shift (docs/NIGHT-SHIFT.md) may have left a PR that adapts
      # the config to this very bump and only works together with it (label
      # `merge-with-bump`). This lane does not merge it. It names and links it
      # on every card below, so "the bump broke" or "the bump is staged"
      # arrives with the prepared fix attached. Read-only, and any failure
      # (offline, no credential, label not created yet) means no note.
      prep_note=""
      prep_url=""
      if prep_json=$(timeout 20 gh pr list --state open --label merge-with-bump \
          --json number,title,url --limit 3 2>/dev/null) \
        && [[ $(jq 'length' <<<"$prep_json" 2>/dev/null || echo 0) -gt 0 ]]; then
        prep_note=$'\n\n'"Prepared for this bump (docs/NIGHT-SHIFT.md): $(jq -r \
          '[.[] | "#\(.number) \(.title)"] | join("; ")' <<<"$prep_json")"
        prep_url=$(jq -r '.[0].url' <<<"$prep_json")
      fi

      # Sync with origin first so we never update/commit on stale history.
      # --autostash (not a manual stash) keeps uncommitted work — e.g. the
      # journal diary's pending docs/known-issues.md edits — riding the
      # rebase; a conflict aborts the pull with the work restored intact.
      if ! git pull --rebase --autostash 2>&1; then
        claudeos_notify --urgency=critical \
          "Update Skipped" "git pull --rebase failed — resolve repo state manually."
        exit 1
      fi

      # Update flake inputs
      if ! nix flake update 2>&1; then
        claudeos_notify --urgency=critical \
          "Update Failed" "nix flake update failed. Check network connectivity."
        exit 1
      fi

      # Inputs already current (a manual update landed since last week) →
      # nothing to build, summarize, commit, or apply. Without this the run
      # built the unchanged closure, diffed it against itself, and handed
      # haiku an empty "diff" whose chat reply became the commit message
      # (85aeeb7, e8c1a9a). Stamped as a success: the updater is alive.
      if git diff --quiet -- flake.lock; then
        echo "flake.lock already current — nothing to update."
        date -Iseconds > "$STATE_DIR/last-update"
        exit 0
      fi

      # Test build
      build_output=$(nix build ".#nixosConfigurations.$HOST.config.system.build.toplevel" 2>&1)
      build_status=$?

      if [[ $build_status -eq 0 ]]; then
        # --- VM smoke-test gate -------------------------------------------
        # "passed"   → commit, push, and (autoApply) switch
        # "skipped"  → no usable /dev/kvm: commit and push, never switch
        # "disabled" → vmTest = false: same degraded lane as "skipped"
        # "failed"   → revert flake.lock, notify, exit 1 → self-heal agent
        vm_gate="disabled"
        vm_log=""
        ${lib.optionalString cfg.vmTest ''
          vm_gate="skipped"
          if [[ -r /dev/kvm && -w /dev/kvm ]]; then
            vm_log=$(mktemp -t claudeos-vm-smoke.XXXXXX)
            if vm_build_output=$(nix build \
                ".#nixosConfigurations.$HOST.config.system.build.vm" \
                --out-link ./result-vm 2>&1); then
              # Boot the next generation headless. The in-VM claudeos-vm-smoke
              # service prints CLAUDEOS-SMOKE-PASS/-FAIL on the serial console
              # (captured here) and powers the VM off.
              timeout ${toString cfg.vmTestTimeout} \
                "./result-vm/bin/run-$HOST-vm" </dev/null >"$vm_log" 2>&1 || true
              if grep -q "CLAUDEOS-SMOKE-PASS" "$vm_log"; then
                vm_gate="passed"
              else
                vm_gate="failed"
              fi
            else
              vm_gate="failed"
              echo "VM build failed:" >"$vm_log"
              echo "$vm_build_output" >>"$vm_log"
            fi
          fi
        ''}

        if [[ "$vm_gate" == "failed" ]]; then
          fail_line=$(grep -m1 "CLAUDEOS-SMOKE-FAIL" "$vm_log" \
            || echo "CLAUDEOS-SMOKE-FAIL: VM never reported (timeout, boot hang, or VM build failure)")
          # Echo the serial log into our own journal — claude-heal@ reads the
          # last 200 lines of this unit's journal, so this hands the excerpt
          # to the self-heal agent.
          echo "=== VM smoke-test gate failed — update blocked ==="
          echo "$fail_line"
          echo "--- last 120 lines of VM serial console ---"
          tail -n 120 "$vm_log" || true
          claudeos_notify --urgency=critical \
            "Update Blocked: VM Smoke Test" "$fail_line"
          claudeos_lane_card auto-update "Update blocked: VM smoke test" "📦" critical \
            "$fail_line"$'\n\n'"flake.lock reverted; the self-heal agent has the serial-log excerpt.$prep_note" \
            "$prep_url" "Prep PR"
          git checkout flake.lock
          date -Iseconds > "$STATE_DIR/last-update-revert"
          rm -f ./result ./result-vm "$vm_log"
          exit 1
        fi
        [[ -n "$vm_log" ]] && rm -f "$vm_log"
        # ------------------------------------------------------------------

        # Success — generate changelog
        # stderr stays out: an error message is not a diff to summarize
        diff_output=$(nix store diff-closures /run/current-system ./result 2>/dev/null || true)

        # A lock bump can leave this host's closure untouched (formatter or
        # other-host-only inputs). Empty diff → no model call: an empty
        # prompt draws a chat reply, never a summary.
        changelog=""
        if [[ -n "''${diff_output//[[:space:]]/}" ]]; then
          export CLAUDEOS_AGENT_ACTIVITY="summarizing the update"
          changelog=$(claude_text haiku "Summarize this NixOS package update diff. List notable version bumps and flag potentially breaking changes. 2-3 sentences max. No markdown.

      $diff_output")
        fi

        # Fail closed: only an answer-shaped summary may reach the commit,
        # the generation slug, or the notification. Questions, requests for
        # input, CLI error text, and runaway length all fall back to a
        # deterministic line (claudeos_reply_ok, lib/claude-script.nix).
        today=$(date -I)
        if claudeos_reply_ok "$changelog" 120 4; then
          # --local: the changelog IS already a haiku summary — deriving
          # the slug from it locally avoids a second model call per run
          echo "$changelog" | claude-name-generation --local --fallback "flake-update-$(date +%m%d)" > /dev/null
        else
          changelog="Flake inputs updated ($today)"
          claude-name-generation --fallback "flake-update-$(date +%m%d)" < /dev/null > /dev/null
        fi

        # Commit and push (retry once after rebase in case origin moved mid-run).
        # The subject is deterministic; the model's prose lives in the body,
        # where a bad summary can mislead a reader but never a subject line.
        git add flake.lock generation-label
        git commit -m "chore: weekly flake update $today" -m "$changelog"
        if ! gh auth token >/dev/null 2>&1; then
          claudeos_notify --urgency=critical \
            "Push Skipped" "flake.lock committed locally — no GitHub credential in this context (keyring locked, no sops automation token). Push manually."
        elif ! git push; then
          if ! { git pull --rebase && git push; }; then
            claudeos_notify --urgency=critical \
              "Push Failed" "flake.lock committed locally but not pushed — push manually."
          fi
        fi

        date -Iseconds > "$STATE_DIR/last-update"
        claudeos_agent_done "flake updated: $changelog"
        claudeos_notify "Flake Updated" "$changelog"
        # Durable record (Phase 4). Emitted under the stable "auto-update" id,
        # so the autoApply branch below can REPLACE it with the applied state
        # rather than stack a second card.
        claudeos_lane_card auto-update "Flake updated" "📦" normal \
          "$changelog"$'\n\n'"VM gate: $vm_gate — built and pushed; apply with 'rebuild'.$prep_note" \
          "$prep_url" "Prep PR"

        ${lib.optionalString cfg.autoApply ''
          if [[ "$vm_gate" == "passed" ]]; then
            # /run/wrappers/bin/sudo explicitly: the preamble PATH (and a
            # systemd user unit's inherited PATH) resolves plain `sudo` to the
            # non-setuid store binary, which cannot elevate ("sudo must be
            # owned by uid 0"). Interactive shells never hit this — wrappers
            # come first there — so it only bites in unit context.
            # `boot`, deliberately NOT `switch`. A live switch activates the new
            # generation under a running graphical session: long-lived processes
            # keep their old /nix/store paths mapped, while anything spawned
            # afterwards gets the new closure. That split-brain wedged hyprlock
            # on gti 2026-08-15 — the session had been up since 08-10 on
            # Hyprland 0.56.1, the 03:41 switch moved the system to 0.56.2, and
            # the next idle-lock launched a 0.56.2-era hyprlock against the
            # still-running 0.56.1 compositor. It never re-armed; seven
            # subsequent lock triggers were short-circuited by the
            # `pidof hyprlock ||` guard. (At the time, Hyprland's own recovery
            # advice — `hyprctl eval` — was also unavailable, because it is
            # gated on the Lua config manager and we were still on .conf. The
            # config has since migrated to Lua, so that hatch now works; the
            # staging fix below is what keeps the wedge from happening at all.)
            # See docs/known-issues.md 2026-08-15.
            #
            # `boot` stages the generation as the next boot default and leaves
            # the running system untouched, so the closure only ever changes
            # across a reboot — where nothing has stale paths mapped.
            if /run/wrappers/bin/sudo /run/current-system/sw/bin/nixos-rebuild boot --flake "$CLAUDEOS_DIR#$HOST" 2>&1; then
              claudeos_notify \
                "Update Staged" "VM smoke test green — applied on next reboot."
              claudeos_lane_card auto-update "Flake updated & staged" "📦" normal \
                "$changelog"$'\n\n'"VM gate passed — staged on $HOST, active after next reboot.$prep_note" \
                "$prep_url" "Prep PR"
            else
              claudeos_notify --urgency=critical \
                "Rebuild Failed" "VM gate was green but staging failed. Run 'rebuild' manually."
              claudeos_lane_card auto-update "Update built, staging failed" "📦" critical \
                "$changelog"$'\n\n'"VM gate was green but nixos-rebuild boot failed — run 'rebuild' manually.$prep_note" \
                "$prep_url" "Prep PR"
              rm -f ./result ./result-vm
              exit 1
            fi
          else
            # KVM unavailable or vmTest disabled: build-only lane, never switch
            claudeos_notify \
              "Auto-Apply Skipped" "VM gate did not run (state: $vm_gate) — update built and pushed only. Apply with 'rebuild'."
          fi
        ''}
      else
        # Build failed — diagnose and revert. Opus: fires at most weekly and
        # only on failure, and post-update eval errors are exactly the gnarly
        # diagnosis work the stronger model is better at (cost doctrine: rare
        # high-stakes calls get opus).
        export CLAUDEOS_AGENT_ACTIVITY="diagnosing the failed build"
        diagnosis=$(claude_text opus "This NixOS build failed after flake update. Diagnose the issue briefly and suggest a fix. No markdown.

      $build_output")

        [[ -z "$diagnosis" ]] && diagnosis="Build failed after flake update. Run 'nix log' to see details."

        claudeos_notify --urgency=critical \
          "Update Build Failed" "$diagnosis"
        claudeos_lane_card auto-update "Update build failed" "📦" critical \
          "$diagnosis"$'\n\n'"flake.lock reverted.$prep_note" \
          "$prep_url" "Prep PR"

        # Revert flake.lock
        git checkout flake.lock
        date -Iseconds > "$STATE_DIR/last-update-revert"
      fi

      rm -f ./result ./result-vm
    '';
  };
in
{
  options.claude-os.autoUpdate = {
    enable = lib.mkEnableOption "weekly automated NixOS flake updates with Claude review";

    autoApply = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Whether to automatically run nixos-rebuild switch after a successful
        update build. Only happens when the VM smoke-test gate ran and was
        green; without usable KVM the run degrades to build-only (commit and
        push, no switch).
      '';
    };

    vmTest = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Gate updates on booting the freshly built generation in a throwaway
        QEMU VM (multi-user.target reached, no failed units, display manager active).
        Requires /dev/kvm; skipped gracefully when it is absent.
      '';
    };

    vmTestTimeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds the smoke-test VM gets to report a verdict before the run is declared red.";
    };

    schedule = lib.mkOption {
      type = lib.types.str;
      default = "Sat *-*-* 03:00:00";
      description = "Systemd calendar expression for when to run updates.";
    };
  };

  config = lib.mkIf cfg.enable {
    # autoApply needs root from a timer context. Scoped passwordless
    # nixos-rebuild for wheel — consistent with the decided security posture
    # (PHILOSOPHY.md: "Claude autonomy over hardening"); the gate in front of
    # it is the VM boot, not a password prompt.
    security.sudo-rs.extraRules = lib.mkIf cfg.autoApply [
      {
        groups = [ "wheel" ];
        commands = [
          {
            command = "/run/current-system/sw/bin/nixos-rebuild";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    # Throwaway VM used by the smoke-test gate. Boots the next generation
    # headless before it may touch the real machine; strips hardware-specific
    # config that cannot exist inside QEMU. sops secrets cannot decrypt in the
    # VM (the host SSH key never leaves the host). Under userborn sops-nix
    # installs them from sops-install-secrets.service instead of an activation
    # script, and a unit that cannot decrypt fails and would redden the gate
    # for a reason that says nothing about the generation, so that unit is
    # switched off below. The gate therefore proves nothing about secrets;
    # tests/rust-foundation.nix covers the unit's ordering with a test key.
    virtualisation.vmVariant = lib.mkIf cfg.vmTest {
      virtualisation = {
        memorySize = 4096; # MiB
        cores = 2;
        graphics = false; # serial console only — the gate greps it; no GPU
        diskImage = null; # tmpfs root: nothing written, fully throwaway
      };

      # Hardware the VM does not have: disko's fileSystems point at real
      # partitions (the qemu-vm module supplies its own), snapper and scrub
      # need real btrfs, scx/thermald/fwupd need real hardware. throttled
      # (Intel CPU throttling fix, pulled in transitively by gti's
      # nixos-hardware dell-xps-13-9370 profile) reads real Intel MSRs and
      # crashes under QEMU — caught the auto-update VM gate red (throttled.service
      # in the failed-units list) on 2026-07-18.
      disko.enableConfig = lib.mkVMOverride false;
      services.snapper.configs = lib.mkVMOverride { };
      services.btrfs.autoScrub.enable = lib.mkVMOverride false;
      services.scx-loader.enable = lib.mkVMOverride false;
      services.thermald.enable = lib.mkVMOverride false;
      services.fwupd.enable = lib.mkVMOverride false;
      services.throttled.enable = lib.mkVMOverride false;
      boot.plymouth.enable = lib.mkVMOverride false;
      systemd.services.sops-install-secrets.enable = lib.mkVMOverride false;

      systemd.services.claudeos-vm-smoke = {
        description = "ClaudeOS boot smoke test — report verdict on serial console, then power off";
        wantedBy = [ "multi-user.target" ];
        path = [
          pkgs.systemd
          pkgs.coreutils
          pkgs.gawk
          pkgs.findutils
          pkgs.gnugrep # Hyprland --verify-config output matching
        ];
        # Type=exec, not oneshot: the boot transaction must be able to finish
        # while we wait on it, or `is-system-running --wait` deadlocks on our
        # own startup job.
        serviceConfig.Type = "exec";
        script = ''
          exec > /dev/console 2>&1
          # Wait for the startup transaction to settle ("running"/"degraded")
          status=$(systemctl is-system-running --wait || true)
          multiuser=$(systemctl is-active multi-user.target || true)
          # The login manager (greetd since the GNOME rip-out; GDM before)
          # runs as display-manager.service — never assert a literal
          # gdm/greetd unit name (that literal-unit assumption caused the
          # month-long silent-revert bug, PR #29).
          displaymgr=$(systemctl is-active display-manager.service || true)
          failed=$(systemctl --failed --no-legend --plain | awk '{print $1}' | xargs || true)

          # --- Accounts and time sync --------------------------------------
          # userborn creates accounts from a unit, not from activation, so
          # "the primary user exists" is now something a boot can get wrong
          # while every unit still reports active. A boot without the account
          # is a boot nobody can log in to, so that one gates. The rest is
          # printed for whoever reads the serial log. The VM starts from an
          # empty /etc, so the account is always freshly created (and locked)
          # here: whether an EXISTING password survives is not something this
          # VM can show. tests/rust-foundation.nix does that.
          if account_ids=$(id ${user} 2>&1); then account=ok; else account=missing; fi
          echo "CLAUDEOS-SMOKE-ACCOUNT $account userborn=$(systemctl is-active userborn.service || true) $account_ids home=$(stat -c '%U:%G:%a' /home/${user} 2>&1 || true) user-manager=$(systemctl is-active "user@$(id -u ${user} 2>/dev/null || echo none).service" || true)"
          echo "CLAUDEOS-SMOKE-TIMESYNC ntpd-rs=$(systemctl is-active ntpd-rs.service || true) systemd-timesyncd=$(systemctl is-active systemd-timesyncd.service || true)"
          # Which boot path this was: a plain or overlay /etc, and whether the
          # generation carries the bash prepare-root (absent under nixos-init,
          # modules/common/rust-init.nix). Printed so a green run of the
          # rust-init entry's VM is known to have been one.
          if [ -e /run/booted-system/prepare-root ]; then bootpath=prepare-root; else bootpath=nixos-init; fi
          echo "CLAUDEOS-SMOKE-BOOTPATH $bootpath etc=$(awk '$2 == "/etc" { print $3; found = 1 } END { if (!found) print "plain" }' /proc/mounts)"

          # --- Hyprland config verification --------------------------------
          # The unit checks above all pass for a system whose *session* is
          # broken: display-manager.service is greetd, which runs BEFORE any
          # session exists, so a hyprland.conf Hyprland refuses to parse is
          # invisible to them. `nix build` can't see it either — it only
          # checks Nix eval, never the generated file's contents (CLAUDE.md,
          # "Compositor config isn't validated by the build").
          #
          # `Hyprland --verify-config` closes that gap. Verified on gti
          # 2026-08-15 against 0.56.2, three distinct outcomes:
          #   exit 0,   "config ok"                → parses
          #   exit 1,   "Config error in file ..." → genuinely broken. Catches
          #             the windowrule comma-grammar footgun that sat silently
          #             inert in this repo until 2026-07-11 ("invalid field
          #             float: missing a value").
          #   exit 134, "XDG_RUNTIME_DIR is not set!" → the verifier could not
          #             RUN. This aborts *identically* for a good and a broken
          #             config, so it must never be read as a verdict. We set
          #             XDG_RUNTIME_DIR to avoid it, but a future Hyprland
          #             could add another precondition — hence the third state.
          hyprcfg=skipped
          hyprcfg_out=""
          ${lib.optionalString canVerifyHypr ''
            hyprcfg_out=$(XDG_RUNTIME_DIR=/run HOME=/tmp \
              ${hyprPkg}/bin/Hyprland --verify-config -c ${hyprCfgFile} 2>&1) && hyprcfg_rc=0 || hyprcfg_rc=$?
            if [ "$hyprcfg_rc" = 0 ] && printf '%s' "$hyprcfg_out" | grep -q "config ok"; then
              hyprcfg=ok
            elif printf '%s' "$hyprcfg_out" | grep -q "Config error"; then
              hyprcfg=broken
            else
              hyprcfg=unverifiable
            fi
            echo "CLAUDEOS-HYPRCFG $hyprcfg (rc=$hyprcfg_rc)"
            [ "$hyprcfg" = ok ] || printf '%s\n' "$hyprcfg_out"
          ''}

          # TODO(tom): decide the verdict policy for $hyprcfg and fold it into
          # the condition below. The three states are ok / broken / unverifiable
          # (plus "skipped" on a host with no Hyprland). "broken" must clearly
          # fail. The real decision is "unverifiable":
          #
          #   fail-closed — treat unverifiable as a red gate. Never silently
          #     loses the protection, but a Hyprland quirk that breaks the
          #     verifier blocks the weekly update until someone intervenes.
          #
          #   fail-open — treat unverifiable as a pass and rely on the printed
          #     CLAUDEOS-HYPRCFG line. Updates keep flowing, but the guard goes
          #     quiet exactly when it stops working — which is how the
          #     literal-unit-name assumption caused the month-long silent
          #     revert in PR #29.
          #
          # Worth weighing against 0.57: when .conf support is removed, an
          # un-migrated config becomes "broken" here, and that is precisely the
          # case this gate exists to catch before it reaches the boot menu.
          if [ "$multiuser" = "active" ] && [ "$displaymgr" = "active" ] && [ "$account" = "ok" ] && [ -z "$failed" ]; then
            echo "CLAUDEOS-SMOKE-PASS status=$status"
          else
            echo "CLAUDEOS-SMOKE-FAIL status=$status multi-user=$multiuser display-manager=$displaymgr account=$account hyprcfg=$hyprcfg failed=''${failed:-none}"
            for u in $failed; do
              echo "--- journal: $u ---"
              journalctl -u "$u" -n 30 --no-pager || true
            done
          fi
          systemctl poweroff --no-wall
        '';
      };
    };

    systemd.user.services.claudeos-auto-update = {
      description = "ClaudeOS automated flake update with Claude review";
      # This unit's own script content (opus/sonnet swap, notify wording, …)
      # changes with the very generation switch it runs (autoApply branch,
      # sudo nixos-rebuild switch above). switch-to-configuration restarts
      # changed user units by default, which SIGTERMs this instance out from
      # under itself mid-switch — observed 2026-07-11 and 2026-07-26 as a
      # `code=killed, status=15/TERM` a few minutes into the switch. Disable
      # the self-restart; the next timer firing already picks up the new
      # script.
      restartIfChanged = false;
      stopIfChanged = false;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = toString updateScript;
        TimeoutStartSec = "45min";
      };
    };

    systemd.user.timers.claudeos-auto-update = {
      description = "Weekly ClaudeOS flake update";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = "1h";
      };
    };
  };
}
