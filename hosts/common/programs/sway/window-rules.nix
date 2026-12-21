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

      # Keep terminal windows out of screenshots and screen recordings.
      { command = "hide_from_capture on"; criteria = { app_id = "^com.mitchellh.ghostty$"; }; }


      { command = "title_format \"[X11] %title\""; criteria = { shell = "xwayland"; }; }
      { command = "title_format \"[WL] %title\""; criteria = { shell = "xdg_shell"; }; }
#      { command = "inhibit_idle open"; criteria = { app_id = "gamescope"; title = "Overwatch"; }; }

    ];
    workspaceLayout = "tabbed";
  };
}
