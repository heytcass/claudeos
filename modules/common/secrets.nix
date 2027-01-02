{ lib, user, ... }:

{
  sops = {
    defaultSopsFile = ../../secrets/secrets.yaml;
    # Decryption uses the SSH host key automatically (sops.age.sshKeyPaths),
    # which is available during early boot — unlike a user home directory key.
  };

  # Every secret is user-owned, mode 0400. The two jasper_google_client_* are
  # the Google OAuth app the morning desk's gcalcli uses (the name is history:
  # the Jasper lane that first used them was retired 2026-12-23, and its
  # weather/routes/home-address entries are no longer declared, though they
  # were removed from secrets.yaml on 2027-01-01). unifi_api_key is read straight
  # from its /run/secrets path by the UniFi MCP server's launcher in .mcp.json at
  # server start (it is
  # never hardcoded in git again); github_automation_token is the headless
  # automation lane's fine-grained PAT (exported as GH_TOKEN by
  # claudeos_export_gh_token in lib/claude-script.nix — see docs/SECRETS.md).
  # The two home_assistant_* are the instance URL and a long-lived access
  # token: the bar's screensaver reads them from /run/secrets for its weather
  # and Home tile (home/quickshell/HomeAssistant.qml).
  sops.secrets =
    lib.genAttrs
      [
        "jasper_google_client_id"
        "jasper_google_client_secret"
        "unifi_api_key"
        "github_automation_token"
        "home_assistant_url"
        "home_assistant_token"
      ]
      (_: {
        owner = user;
        mode = "0400";
      });
}
