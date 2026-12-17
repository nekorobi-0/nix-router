{ wan, lanInterfaces }:
{ config, lib, ... }:
{
  options.networking.nix-router.extraForwardRules = lib.mkOption {
    type = lib.types.lines;
    default = "";
    internal = true;
  };

  config = {
    # FORWARD is owned by wan-guard; the standard NixOS firewall still owns INPUT.
    networking.firewall.filterForward = false;
    networking.nftables.tables.wan-guard = {
      family = "inet";
      content = lib.replaceStrings
        [ "@WAN@" "@LAN_INTERFACES@" "# @EXTRA_FORWARD_RULES@" ]
        [
          wan
          (lib.concatMapStringsSep ", " (name: ''"${name}"'') lanInterfaces)
          config.networking.nix-router.extraForwardRules
        ]
        (builtins.readFile ./wan-firewall.nft);
    };

    # Avoid Docker imposing a second default-drop policy on this router's LAN traffic.
    virtualisation.docker.daemon.settings.ip-forward-no-drop = true;
  };
}
