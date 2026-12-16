# VM test for the exec counter (modules/apps/closure-usage.nix): the one part
# of use-driven closure that no build can check. It needs a real kernel to
# trace, and it has to reach it from inside the unit's sandbox, which is
# exactly what a too-tight capability set or a read-only /sys breaks.
#
# Runs the real module, unmodified, and asserts:
#   - the tracing instance comes up under the unit's hardening
#   - an exec through a profile symlink is counted under the store package it
#     resolves to, by name only
#   - stopping the unit flushes; a second run on the same day adds to the file
#   - a process that was already running is seen without having been exec'd
#   - a trace reader that dies takes the unit down loudly (and systemd retries)
#   - the periodic flush works with the unit left alone
#   - claudeos-closure-report joins those counts against a package list
#
# What it cannot cover: the review lane (it needs the Claude CLI, GitHub and
# this repo's checkout), and the comma wrapper (it needs the nix-index
# database input).
#
# Run (needs /dev/kvm, about 8 minutes; most of that is waiting out the
# counter's real 5-minute flush interval):
#   nix build -L --impure --expr '(builtins.getFlake (toString ./.)).inputs.nixpkgs.legacyPackages.x86_64-linux.testers.runNixOSTest ./tests/closure-usage.nix'
{ pkgs, ... }:
let
  # The explicit package list the report is given: hello gets run, tree never.
  manifest = pkgs.writeText "closure-test-manifest.tsv" (
    pkgs.lib.concatMapStrings
      (p: "system\ttests/closure-usage.nix\t${pkgs.lib.getName p}\tpackaged\t${p}\n")
      [
        pkgs.hello
        pkgs.tree
      ]
  );
in
{
  name = "closure-usage";

  nodes.machine = _: {
    imports = [ ../modules/apps/closure-usage.nix ];

    claude-os.closureUsage.enable = true;
    # The lane is a user timer that would only ever exit at its first gate.
    claude-os.closureUsage.review.enable = false;

    environment.systemPackages = [
      pkgs.hello
      pkgs.tree
    ];
    virtualisation.memorySize = 2048;
  };

  testScript = ''
    import re

    unit = "claudeos-exec-counter.service"
    instance = "/sys/kernel/tracing/instances/claudeos-exec"

    def day_file():
        day = machine.succeed("date +%F").strip()
        return f"/var/lib/claudeos-exec/{day}.tsv"

    def hello_count():
        out = machine.succeed(f"cat {day_file()}")
        m = re.search(r"^hello-[0-9.]+\thello\t([0-9]+)$", out, re.M)
        return int(m.group(1)) if m else 0

    def wait_attached():
        # Tracing is on once the unit's instance exists and says so.
        machine.wait_for_unit(unit)
        machine.wait_until_succeeds(f"grep -qx 1 {instance}/tracing_on && pgrep -f 'trace_pip[e]'", timeout=60)
        machine.sleep(1)

    machine.wait_for_unit("multi-user.target")

    with subtest("the tracing instance comes up inside the sandbox"):
        wait_attached()
        print(machine.succeed(f"systemctl status {unit} --no-pager"))
        print(machine.succeed("ps -o rss,vsz,args -C cat,gawk,xargs"))

    with subtest("execs are counted by store package, through profile symlinks"):
        machine.succeed("hello >/dev/null")
        machine.succeed("/run/current-system/sw/bin/hello >/dev/null")
        machine.succeed("$(readlink -f /run/current-system/sw/bin/hello) >/dev/null")
        # Not a store path: must leave no trace.
        machine.succeed("cp $(readlink -f /run/current-system/sw/bin/hello) /tmp/secret-tool && /tmp/secret-tool >/dev/null")
        machine.succeed(f"systemctl stop {unit}")
        machine.fail(f"test -e {instance}")  # the unit cleans up after itself
        out = machine.succeed(f"cat {day_file()}")
        print(out)
        assert hello_count() == 3, f"expected 3 hello execs, got {hello_count()}"
        assert "secret-tool" not in out, "a non-store path was recorded"
        assert "/" not in out, "a path, not a name, was recorded"
        for line in out.splitlines():
            assert re.fullmatch(r"[!-~]+\t[!-~]+\t[0-9]+", line), f"malformed line: {line!r}"

    with subtest("a process that was already running counts as used"):
        out = machine.succeed(f"cat {day_file()}")
        assert re.search(r"^systemd-[^\t]*\tsystemd-journald\t", out, re.M), "journald was not seen"

    with subtest("day files are for local users, not the world"):
        machine.succeed("stat -c '%a %U %G' /var/lib/claudeos-exec | grep -x '750 root users'")
        machine.succeed(f"stat -c '%a %U %G' {day_file()} | grep -x '640 root users'")

    with subtest("a second run on the same day adds to the file"):
        machine.succeed(f"systemctl start {unit}")
        wait_attached()
        machine.succeed("hello >/dev/null")
        machine.succeed(f"systemctl stop {unit}")
        assert hello_count() == 4, f"expected 4 hello execs, got {hello_count()}"

    with subtest("a dead trace reader fails the unit loudly, and systemd retries"):
        # The unit allows itself three starts in ten minutes before it stays
        # dead; the starts above were this test's own, so forget them.
        machine.succeed(f"systemctl reset-failed {unit}")
        machine.succeed(f"systemctl start {unit}")
        wait_attached()
        machine.succeed("pkill -KILL -f 'trace_pip[e]'")
        machine.wait_until_succeeds(
            f"journalctl -u {unit} --no-pager | grep -q 'exec counter: ended on its own'", timeout=60
        )
        machine.wait_until_succeeds(
            f"systemctl show -p NRestarts --value {unit} | grep -qx 1", timeout=90
        )

    with subtest("the periodic flush writes without a stop"):
        wait_attached()
        machine.succeed("hello >/dev/null")
        machine.wait_until_succeeds(
            f"grep -P '^hello-[0-9.]+\\thello\\t5$' {day_file()}", timeout=480
        )
        machine.succeed(f"systemctl is-active {unit}")

    with subtest("the report joins the counts against a package list"):
        tsv = machine.succeed(
            "CLAUDEOS_CLOSURE_MANIFEST=${manifest} claudeos-closure-report --all --tsv"
        )
        print(tsv)
        assert re.search(r"^used\thello\tcli\t.*\t5$", tsv, re.M), "hello should read as used"
        assert re.search(r"^remove\ttree\tcli\t.*\tnever$", tsv, re.M), "tree should read as never run"
        print(machine.succeed("CLAUDEOS_CLOSURE_MANIFEST=${manifest} claudeos-closure-report"))

    print(machine.succeed(f"systemd-analyze security {unit} --no-pager | tail -n 3"))
  '';
}
