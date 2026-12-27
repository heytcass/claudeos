# lib/sonic.nix — the sonic palette: the system's earcons, synthesized at build
# time from the same two sources as everything else it looks and moves like.
#
# The audio twin of the palette (lib/quickshell-theme.nix) and the motion
# language (lib/theme.nix `motion`):
#
#   · pitch    — each base16 accent's HUE is quantized onto a major pentatonic
#                ladder rooted at G3. Pentatonic means any two earcons that
#                overlap are consonant, whatever the scheme.
#   · register — melodies sit in the ladder's second octave (G4 up), the middle
#                of the piano, where the voice is fullest. A light scheme
#                (base00 lightness > ½) sits a fourth higher.
#   · timing   — note lengths and the gaps between strikes are the motion
#                tokens (instant / quick / standard / emphasis / breathe).
#
# Change the Stylix scheme or a motion token and every earcon re-tunes on the
# next rebuild. Nothing is synthesized at runtime: the output is a directory of
# WAVs, copied into the Quickshell config as `sounds/` (home/hyprland.nix) and
# played by Sonic.qml through pw-play.
#
# Voice: a soft felt piano (2026-12-27; "soft glass" before that). A struck
# string can't slide in pitch or swell, so every gesture is said with strikes:
# two notes for a rise or a fall, a roll that gets firmer for a swell. This file
# is the score and decides every number in it; pkgs/sonic-synth (Rust) is the
# instrument and holds the tone color, which is the same for every note.
{
  pkgs,
  lib,
  colors, # config.lib.stylix.colors (bare hex, no '#')
  motion, # lib/theme.nix `motion`
}:
let
  sec = ms: ms / 1000.0;
  d = motion.durations;

  # ---- palette → pitch ----------------------------------------------------
  channel = hex: i: (lib.fromHexString (builtins.substring i 2 hex)) / 255.0;
  rgb =
    hex:
    map (channel hex) [
      0
      2
      4
    ];
  hue =
    hex:
    let
      c = rgb hex;
      r = builtins.elemAt c 0;
      g = builtins.elemAt c 1;
      b = builtins.elemAt c 2;
      mx = lib.max r (lib.max g b);
      mn = lib.min r (lib.min g b);
      delta = mx - mn;
      raw =
        if delta == 0 then
          0.0
        else if mx == r then
          60.0 * ((g - b) / delta)
        else if mx == g then
          60.0 * ((b - r) / delta + 2)
        else
          60.0 * ((r - g) / delta + 4);
    in
    if raw < 0 then raw + 360.0 else raw;
  lightness =
    hex:
    let
      c = rgb hex;
    in
    (lib.foldl' lib.max 0.0 c + lib.foldl' lib.min 1.0 c) / 2;

  round = x: builtins.floor (x + 0.5);
  pentatonic = [
    0
    2
    4
    7
    9
  ];
  # Ladder degree (0 = the root, 5 = an octave up, …) → semitones.
  degreeSemis = n: 12 * (n / 5) + builtins.elemAt pentatonic (lib.mod n 5);
  # A color's place in the ladder's five-note octave: its hue around the wheel,
  # in ten steps, folded into one octave so no scheme leaves the piano's middle.
  stepOf = hex: lib.mod (round (hue hex / 36.0)) 5;

  rootHz = if lightness colors.base00 > 0.5 then 261.63 else 196.0; # C4 / G3

  homeDegree = 5 + stepOf colors.base0D; # Theme.accent — the system's own voice
  home = degreeSemis homeDegree;
  alarm = degreeSemis (5 + stepOf colors.base08); # Theme.urgent

  # ---- the earcons --------------------------------------------------------
  # A note: semitones above the root, when it is struck, how long until the
  # damper stops it (s), how hard it is struck, and how long it rings (1 = the
  # piano's own; it scales every overtone's decay alike).
  # A sound: notes + how loud it is to the ear in dB (pkgs/sonic-synth
  # `ear_loudness`), so loudness is set here, not by register or overlap.
  note =
    {
      semis,
      start ? 0.0,
      dur,
      level ? 1.0,
      ring ? 1.0,
    }:
    {
      inherit
        semis
        start
        dur
        level
        ring
        ;
    };

  # Two strikes, the first still sounding under the second. The gap is one and
  # a half `instant`s: close enough to be one gesture, far enough to hear which
  # way it went.
  gap = 1.5 * sec d.instant;
  gesture = from: to: {
    loudness = -20;
    notes = [
      (note {
        semis = from;
        dur = gap + sec (d.emphasis + d.quick);
        level = 0.78;
      })
      (note {
        semis = to;
        start = gap;
        dur = sec (d.emphasis + d.quick);
      })
    ];
  };

  sounds = {
    # Rise: home, then its fifth — something opened. Fall: the fifth, then
    # home — it arrived.
    agent-start = gesture home (home + 7);
    agent-finish = gesture (home + 7) home;

    # Waiting ("hello"): an agent is blocked on you. Three quick notes run up
    # the ladder from home an `instant` apart, each a little firmer, then one
    # rings out a sixth above home. It stops short of the octave, so it sounds
    # like a question, and four notes can't be mistaken for the rise's two.
    agent-waiting = {
      loudness = -18;
      notes =
        lib.imap0
          (
            i: level:
            note {
              semis = degreeSemis (homeDegree + i);
              start = i * sec d.instant;
              dur = sec d.emphasis;
              inherit level;
            }
          )
          [
            0.6
            0.65
            0.75
          ]
        ++ [
          (note {
            semis = home + 9;
            start = 2 * sec d.quick;
            dur = sec (d.emphasis + d.quick);
            ring = 1.2;
          })
        ];
    };

    # Notifications: one note, home. Urgency is the hand, not the pitch: low is
    # soft and damped early, normal is let ring.
    notif-low = {
      loudness = -28;
      notes = [
        (note {
          semis = home;
          dur = sec d.standard;
          ring = 0.6;
        })
      ];
    };
    notif-normal = {
      loudness = -23;
      notes = [
        (note {
          semis = home;
          dur = sec d.emphasis;
        })
      ];
    };
    # Critical: the urgent color's pitch with its minor third, struck twice.
    # The one sound that leaves the ladder, so it is the one that sounds wrong.
    notif-critical = {
      loudness = -19;
      notes =
        lib.concatMap
          (
            start:
            map
              (
                semis:
                note {
                  inherit semis start;
                  dur = sec d.standard;
                  ring = 0.8;
                }
              )
              [
                alarm
                (alarm + 3)
              ]
          )
          [
            0.0
            (sec d.standard * 0.7)
          ];
    };

    # Login: three palette hues as an open chord, rolled upward a `quick` apart,
    # each struck firmer than the last. The lowest drops to the bottom octave
    # as the bass, with its fifth, and all of it rings together until a
    # `breathe` after the last strike.
    login =
      let
        steps = lib.sort (a: b: a < b) (
          map stepOf [
            colors.base0D
            colors.base0B
            colors.base0E
          ]
        );
        bass = degreeSemis (builtins.head steps);
        roll =
          semis: i: level:
          note {
            inherit semis level;
            start = i * sec d.quick;
            dur = sec (d.breathe + (2 - i) * d.quick);
            ring = 1.9;
          };
      in
      {
        loudness = -20;
        notes = [
          (roll bass 0 0.6)
          (roll (bass + 7) 0 0.45)
          (roll (degreeSemis (5 + builtins.elemAt steps 1)) 1 0.8)
          (roll (degreeSemis (5 + builtins.elemAt steps 2)) 2 1.0)
        ];
      };
  }
  # Level ticks for the OSD: tick-0 … tick-10 climb the ladder, so the pitch
  # IS the level. The same piano note, stopped by the damper after an `instant`.
  # Low levels are a touch quieter too, which keeps the bass notes from thumping.
  // lib.listToAttrs (
    map (i: {
      name = "tick-${toString i}";
      value = {
        loudness = -34 + 0.3 * i;
        notes = [
          (note {
            semis = degreeSemis i;
            dur = sec d.instant;
            ring = 0.35;
          })
        ];
      };
    }) (lib.range 0 10)
  );

  # ---- synthesis ----------------------------------------------------------
  spec = builtins.toJSON {
    sample_rate = 48000;
    root_hz = rootHz;
    tail = 0.05; # the room's last breath after the damper
    inherit sounds;
  };
  synth = pkgs.callPackage ../pkgs/sonic-synth { };
in
pkgs.runCommand "claudeos-sonic"
  {
    inherit spec;
    passAsFile = [ "spec" ];
  }
  ''
    ${lib.getExe synth} "$specPath" "$out"
  ''
