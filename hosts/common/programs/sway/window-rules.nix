{ ... }: {
  wayland.windowManager.sway.config = {
    assigns = {
      "1" = [ { class = "^(vesktop|discord)$"; } { app_id = "^(vesktop|discord)$"; } ];
      "2" = [ { app_id = "edopro"; } { class = "edopro"; } ];
      "5" = [ { class = "^(Audacious|audacious)$"; } { app_id = "^(Audacious|audacious)$"; } ];
    };

    window.commands = [
      # Generic rules first
      { command = "fullscreen 0"; criteria = { app_id = "edopro"; }; }
      { command = "allow_tearing yes"; criteria = { class = "^steam_app.*"; }; }
#      { command = "border pixel 1"; criteria = { class = ".*"; }; }
#    { command = "border pixel 1"; criteria = { app_id = ".*"; }; }
      { command = "border none"; criteria = { class = ".*"; }; }
{ command = "border none"; criteria = { app_id = ".*"; }; }

      # Terminal windows stay visible in screenshots and screen recordings.
      # Notification popups are layer-shell surfaces, not views, so window
      # criteria cannot match them. They are hidden with the
      # layer_hide_from_capture rule below.

      # Hide Horizon from screenshots and streams. It stays visible on screen.
      { command = "hide_from_capture on"; criteria = { app_id = "horizon-electron"; }; }

      { command = "title_format \"[X11] %title\""; criteria = { shell = "xwayland"; }; }
      { command = "title_format \"[WL] %title\""; criteria = { shell = "xdg_shell"; }; }
#      { command = "inhibit_idle open"; criteria = { app_id = "gamescope"; title = "Overwatch"; }; }

    ];
    workspaceLayout = "tabbed";
  };

  # Hide Moonbeauty notification popups from screenshots and streams.
  # They stay visible on screen but are omitted from captured frames.
  wayland.windowManager.sway.extraConfig = ''
    layer_hide_from_capture ^mbs-notif-surface$ on
  '';
}
