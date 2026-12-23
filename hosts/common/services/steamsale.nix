{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.services.steamsale;

  steamCheckScript = pkgs.writeShellScript "check-steam-sales" ''
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$(id -u)/bus"
    SALES_FILE="/home/${cfg.user}/steamsales"

    if [ ! -f "$SALES_FILE" ]; then
      exit 0
    fi

    while IFS= read -r line || [ -n "$line" ]; do
      [[ "$line" =~ ^#.*$ ]] && continue
      [[ -z "''${line// }" ]] && continue

      if [[ "$line" =~ ([0-9]+) ]]; then
        APP_ID="''${BASH_REMATCH[1]}"
      else
        continue
      fi

      # Request both basic details (name) and price overview
      DATA=$(${pkgs.curl}/bin/curl -s "https://store.steampowered.com/api/appdetails?appids=$APP_ID&cc=us&filters=basic,price_overview")

      # One jq pass for success, name, discount and price.
      IFS=$'\t' read -r SUCCESS GAME_NAME DISCOUNT FINAL_PRICE < <(printf '%s' "$DATA" | ${pkgs.jq}/bin/jq -r --arg id "$APP_ID" '
        .[$id] as $d |
        [ ($d.success // false),
          ($d.data.name // ("App " + $id)),
          ($d.data.price_overview.discount_percent // 0),
          ($d.data.price_overview.final_formatted // "Free") ] | @tsv')

      if [ "$SUCCESS" != "true" ]; then
        continue
      fi

      if [ "$DISCOUNT" -ge "${toString cfg.discountThreshold}" ]; then
        ${pkgs.libnotify}/bin/notify-send -u critical \
          "🔥 Steam Sale Alert!" \
          "$GAME_NAME is $DISCOUNT% off! Now $FINAL_PRICE"
      fi
    done < "$SALES_FILE"
  '';
in
{
  options.services.steamsale = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Enable Steam Wishlist Sale Checker.";
    };

    user = mkOption {
      type = types.str;
      default = "moonburst";
      description = "Target user.";
    };

    discountThreshold = mkOption {
      type = types.int;
      default = 80;
      description = "Minimum discount percentage.";
    };

    interval = mkOption {
      type = types.str;
      default = "00/12:00:00";
      description = "Run interval.";
    };
  };

  config = mkIf cfg.enable {
    systemd.user.services."steamsale-checker" = {
      description = "Check Steam Wishlist Discounts";
      unitConfig.ConditionUser = "moonburst";
      serviceConfig = {
        ExecStart = "${steamCheckScript}";
        Type = "oneshot";
      };
    };

    systemd.user.timers."steamsale-checker" = {
      description = "Run Steam Sale Checker Every 12 Hours";
      unitConfig.ConditionUser = "moonburst";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.interval;
        Persistent = true;
      };
    };
  };
}
