# Gemini console keyboard: reuse the verified Gemian XKB symbols and compile
# UK/US console keymaps with ckbcomp.  The default is the Gemini UK map; the
# installed gemini-keymap command can switch to the US variant at runtime.
{ pkgs, geminiDesktopKeyboard, ... }:
let
  keymaps = import ../nix/console-keymaps.nix {
    buildPkgs = pkgs.buildPackages;
    xkbData = geminiDesktopKeyboard.data;
  };
  switch = pkgs.writeShellScriptBin "gemini-keymap" ''
    case "''${1:-}" in
      gb|us)
        exec ${pkgs.kbd}/bin/loadkeys "${keymaps}/share/keymaps/gemini-$1.map"
        ;;
      *)
        echo "usage: gemini-keymap gb|us" >&2
        exit 2
        ;;
    esac
  '';
in {
  console.packages = [ keymaps ];
  console.keyMap = "${keymaps}/share/keymaps/gemini-gb.map";
  environment.systemPackages = [ switch ];
  services.xserver.xkb = {
    layout = "gemini";
    variant = "gb";
    model = "pc105";
    dir = "${geminiDesktopKeyboard.data}/share/X11/xkb";
  };
  environment.sessionVariables.XKB_CONFIG_ROOT = "${geminiDesktopKeyboard.data}/share/X11/xkb";
}
