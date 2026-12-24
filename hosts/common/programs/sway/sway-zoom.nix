{ lib, ... }: {
  # Real-time magnifier for Sway. The patches add a `zoom` command that
  # magnifies the focused output around the mouse pointer. The overlay runs
  # before other Sway overlays (such as moonbeauty's capture patch).
  nixpkgs.overlays = lib.mkBefore [
    (final: prev: {
      wlroots_0_20 = prev.wlroots_0_20.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./wlroots-zoom.patch
        ];
      });
      sway-unwrapped = (prev.sway-unwrapped.override {
        wlroots_0_20 = final.wlroots_0_20;
      }).overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./sway-zoom.patch
        ];
      });
    })
  ];
}
