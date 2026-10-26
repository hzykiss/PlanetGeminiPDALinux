{ buildPkgs, xkbData }:
buildPkgs.runCommand "gemini-console-keymaps" {
  nativeBuildInputs = [ buildPkgs.ckbcomp ];
} ''
  mkdir -p "$out/share/keymaps"
  for variant in gb us; do
    XKB_CONFIG_ROOT=${xkbData}/share/X11/xkb \
      ${buildPkgs.ckbcomp}/bin/ckbcomp \
        -I${xkbData}/share/X11/xkb \
        -model pc105 -layout gemini -variant "$variant" \
        > "$out/share/keymaps/gemini-$variant.map"
    test -s "$out/share/keymaps/gemini-$variant.map"
  done
''
