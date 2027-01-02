pragma Singleton
// The pragma must stay on line 1, above every comment (see Contexts.qml).
// HomeAssistant.qml — the house, as the Screensaver shows it: outdoor weather
// with a two-day forecast, the indoor temperature and what the thermostat is
// doing, lights on, and locks (when the house has any).
//
// Two sops secrets feed it:
//   /run/secrets/home_assistant_url    — the instance's base URL
//   /run/secrets/home_assistant_token  — a long-lived access token
// They are declared in modules/common/secrets.nix only once both values are
// in secrets/secrets.yaml (sops-nix fails the build on a declared secret the
// file lacks); until then this stays silent.
// Neither is read into QML: the probe's shell reads both and only the answer
// comes back. With either missing, or the house unreachable (laptop away from
// home), `ok` stays false and the Screensaver simply leaves its weather block
// and Home tile out.
//
// No entity ids are configured. One template call asks Home Assistant for the
// first weather and the first climate entity and counts lights and locks by
// domain, so the repo names nothing in the house. The daily forecast needs a
// second call (weather.get_forecasts), made for the entity the first one found.
import QtQuick
import Quickshell
import Quickshell.Io

Singleton {
    id: root

    // False until a poll succeeds; false again when one fails.
    property bool ok: false
    // ms epoch of the last successful poll.
    property double updated: 0

    // Outdoors. `condition` is Home Assistant's own word (partlycloudy, …);
    // conditionText() turns it into English.
    property string condition: ""
    property var temperature: null
    property string unit: ""
    // [{d, hi, lo, c, p}] — today, then tomorrow (daily forecast).
    property var forecast: []

    // Indoors.
    property var inside: null
    property var target: null
    property string hvac: "" // heating / cooling / idle / off / ""
    property int lightsOn: 0
    property int locks: 0
    property int unlocked: 0

    function conditionText(c) {
        const words = {
            "clear-night": "Clear",
            "cloudy": "Cloudy",
            "exceptional": "Severe weather",
            "fog": "Fog",
            "hail": "Hail",
            "lightning": "Thunderstorms",
            "lightning-rainy": "Thunderstorms",
            "partlycloudy": "Partly cloudy",
            "pouring": "Heavy rain",
            "rainy": "Rain",
            "snowy": "Snow",
            "snowy-rainy": "Sleet",
            "sunny": "Sunny",
            "windy": "Windy",
            "windy-variant": "Windy"
        };
        return words[c] ?? "";
    }

    // Poll now unless the last good reading is younger than `maxAge` ms. The
    // Screensaver calls this as it appears, so a laptop that just came home
    // does not show a blank for up to one timer interval.
    function refresh(maxAge) {
        if (!probe.running && Date.now() - root.updated > (maxAge ?? 0))
            probe.running = true;
    }

    // Rendered by Home Assistant, which returns the JSON text. Double quotes
    // throughout so the shell can carry it in one single-quoted argument.
    readonly property string template: '{% set w = states.weather | first | default(none) %}' + '{% set c = states.climate | first | default(none) %}' + '{{ {"we": w.entity_id if w else "", "cond": w.state if w else "",' + ' "temp": w.attributes.temperature if w else none,' + ' "unit": w.attributes.temperature_unit if w else "",' + ' "inside": c.attributes.current_temperature if c else none,' + ' "target": c.attributes.temperature if c else none,' + ' "hvac": (c.attributes.hvac_action | default(c.state)) if c else "",' + ' "lights": states.light | selectattr("state", "eq", "on") | list | count,' + ' "locks": states.lock | list | count,' + ' "unlocked": states.lock | selectattr("state", "eq", "unlocked") | list | count} | tojson }}'

    // One line per poll: "@" + {s: state, f: forecast}, or "@" alone for "no
    // answer" (same sentinel contract as Health.qml). $1 is the template.
    Process {
        id: probe
        command: ["sh", "-c", "U=$(cat /run/secrets/home_assistant_url 2>/dev/null); T=$(cat /run/secrets/home_assistant_token 2>/dev/null); " + "if [ -z \"$U\" ] || [ -z \"$T\" ]; then echo @; exit 0; fi; U=${U%/}; " + "ha() { curl -sf -m 10 -H \"Authorization: Bearer $T\" -H 'Content-Type: application/json' -d \"$2\" \"$U$1\" 2>/dev/null; }; " + "S=$(ha /api/template \"$(jq -cn --arg t \"$1\" '{template: $t}')\" | jq -c . 2>/dev/null); " + "if [ -z \"$S\" ]; then echo @; exit 0; fi; " + "E=$(printf '%s' \"$S\" | jq -r '.we // empty'); F='[]'; " + "if [ -n \"$E\" ]; then F=$(ha '/api/services/weather/get_forecasts?return_response' \"$(jq -cn --arg e \"$E\" '{entity_id: $e, type: \"daily\"}')\" | jq -c '[.service_response[].forecast[0:2][] | {d: .datetime, hi: .temperature, lo: .templow, c: .condition, p: .precipitation_probability}]' 2>/dev/null); fi; " + "echo \"@$(jq -cn --argjson s \"$S\" --argjson f \"${F:-[]}\" '{s: $s, f: $f}')\"", "sh", root.template]
        stdout: SplitParser {
            onRead: line => {
                const t = line.trim();
                if (!t.startsWith("@"))
                    return;
                let d = null;
                try {
                    d = JSON.parse(t.slice(1));
                } catch (e) {
                    // "@" alone, or a cut-off line: no answer this poll.
                    root.ok = false;
                    return;
                }
                const s = d.s ?? {};
                root.condition = s.cond ?? "";
                root.temperature = typeof s.temp === "number" ? s.temp : null;
                root.unit = s.unit ?? "";
                root.inside = typeof s.inside === "number" ? s.inside : null;
                root.target = typeof s.target === "number" ? s.target : null;
                root.hvac = s.hvac ?? "";
                root.lightsOn = s.lights ?? 0;
                root.locks = s.locks ?? 0;
                root.unlocked = s.unlocked ?? 0;
                root.forecast = Array.isArray(d.f) ? d.f : [];
                root.updated = Date.now();
                root.ok = true;
            }
        }
    }
    Timer {
        interval: 900000 // 15 min — weather and a thermostat move slowly
        running: true
        repeat: true
        triggeredOnStart: true
        onTriggered: probe.running = true
    }
}
