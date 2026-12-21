{ ... }: {
  # Build sway with the hide_from_capture command (hide windows from
  # screenshots and screen recordings).
  nixpkgs.overlays = [
    (final: prev: {
      wlroots_0_20 = prev.wlroots_0_20.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./wlroots-hide-from-capture.patch
        ];
      });
      sway-unwrapped = (prev.sway-unwrapped.override {
        wlroots_0_20 = final.wlroots_0_20;
      }).overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [
          ./sway-hide-from-capture.patch
        ];
      });
    })
  ];
}
