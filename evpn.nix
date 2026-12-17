{ bgpAs, bgpRouterId, staticPeers, lanInterfaces }:
{ config, lib, ... }:

let
  inherit (lib) mkEnableOption mkIf mkOption types;
  cfg = config.services.nix-router-evpn;
  ipv4 = "((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])[.]){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  ipv4Type = types.strMatching ipv4;
  peers = builtins.attrNames cfg.peers;
  newPeers = lib.filter (peer: !(builtins.hasAttr peer staticPeers)) peers;
  externalPeers = lib.filter (peer: cfg.peers.${peer} != bgpAs) peers;
  vrf = "vrf-evpn";
  bridge = "evpn-l3";
  vxlan = "vxlan-evpn";
  tunnel = "ip6tnl1";
  table = 1100;
  tenantInterfaces = ''{ "${bridge}", "${vrf}" }'';
  nftInterfaces = lib.concatMapStringsSep ", " (name: ''"${name}"'') lanInterfaces;
  peerLines = indent: members: render:
    lib.concatMapStringsSep "\n" (peer: lib.concatMapStringsSep "\n"
      (line: indent + line) (render peer)) members;
in
{
  options.services.nix-router-evpn = {
    enable = mkEnableOption "an IPv4 Proxmox EVPN exit through Xpass";

    advertiseDefault = mkOption {
      type = types.bool;
      default = true;
      description = "Advertise an IPv4 EVPN default route to the configured peers.";
    };

    vtepAddress = mkOption {
      type = ipv4Type;
      description = "IPv4 address already configured on this router's underlay LAN.";
    };

    peers = mkOption {
      type = types.attrsOf (types.ints.between 1 4294967294);
      default = { };
      description = "IPv4 EVPN peers, keyed by address with their remote AS as the value.";
    };

    ebgpMultihop = mkOption {
      type = types.nullOr (types.ints.between 2 255);
      default = null;
      description = "TTL for eBGP EVPN sessions to peers reached through the routed underlay.";
    };

    remoteVteps = mkOption {
      type = types.listOf ipv4Type;
      default = peers;
      defaultText = lib.literalExpression "builtins.attrNames config.services.nix-router-evpn.peers";
      description = "Underlay source addresses permitted to send VXLAN traffic.";
    };

    l3Vni = mkOption {
      type = types.ints.between 1 16777215;
      description = "VRF VXLAN ID of the Proxmox EVPN Zone.";
    };

    routeTarget = mkOption {
      type = types.strMatching "([0-9]+|(${ipv4})):([0-9]+)";
      description = "Import and export route target of the Proxmox EVPN IP-VRF.";
    };

    tenantPrefix = mkOption {
      type = types.strMatching "${ipv4}/([1-9]|[12][0-9]|3[0-2])";
      description = "IPv4 subnet accepted from EVPN and routed back into its VRF after reverse NAT.";
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = peers != [ ] && lib.all (peer: builtins.match ipv4 peer != null) peers;
        message = "services.nix-router-evpn.peers requires at least one IPv4 peer.";
      }
      {
        assertion = cfg.remoteVteps != [ ];
        message = "services.nix-router-evpn.remoteVteps requires at least one IPv4 address.";
      }
      {
        assertion = lib.all (peer: (staticPeers.${peer} or cfg.peers.${peer}) == cfg.peers.${peer}) peers;
        message = "An EVPN peer that already has an IPv4 BGP session must use its existing remote AS.";
      }
      {
        assertion = !(builtins.hasAttr "172.16.0.2" cfg.peers);
        message = "Peer 172.16.0.2 disables BGP capability negotiation and cannot be used for EVPN.";
      }
    ];

    systemd.network = {
      netdevs = {
        "60-evpn-vrf" = {
          netdevConfig = { Name = vrf; Kind = "vrf"; };
          vrfConfig.Table = table;
        };
        "60-evpn-bridge".netdevConfig = { Name = bridge; Kind = "bridge"; };
        "60-evpn-vxlan" = {
          netdevConfig = { Name = vxlan; Kind = "vxlan"; MTUBytes = 1450; };
          vxlanConfig = {
            VNI = cfg.l3Vni;
            Local = cfg.vtepAddress;
            DestinationPort = 4789;
            Independent = true;
            MacLearning = false;
          };
        };
      };

      networks = {
        "60-evpn-vrf" = {
          matchConfig.Name = vrf;
          linkConfig.RequiredForOnline = false;
          networkConfig = { LinkLocalAddressing = "no"; ConfigureWithoutCarrier = true; };
        };
        "60-evpn-bridge" = {
          matchConfig.Name = bridge;
          linkConfig.RequiredForOnline = false;
          networkConfig = { VRF = vrf; LinkLocalAddressing = "no"; ConfigureWithoutCarrier = true; };
        };
        "60-evpn-vxlan" = {
          matchConfig.Name = vxlan;
          linkConfig.RequiredForOnline = false;
          networkConfig = { Bridge = bridge; LinkLocalAddressing = "no"; };
          bridgeConfig.Learning = false;
        };
        # The tenant can reach only Xpass. After reverse NAT, look up the VM in
        # the EVPN table without importing tenant routes into global BGP.
        "30-ip6tnl1" = {
          routes = [ { Destination = "0.0.0.0/0"; Table = table; } ];
          routingPolicyRules = [
            {
              IncomingInterface = tunnel;
              To = cfg.tenantPrefix;
              Table = table;
              Priority = 900;
            }
          ];
        };
      };
    };

    networking.nix-router.extraForwardRules = ''
      iifname ${tenantInterfaces} oifname "${tunnel}" ip saddr ${cfg.tenantPrefix} ct state { new, established, related } counter accept
      iifname ${tenantInterfaces} counter drop
      oifname ${tenantInterfaces} iifname "${tunnel}" ip daddr ${cfg.tenantPrefix} ct state { established, related } ct status snat counter accept
      oifname ${tenantInterfaces} counter drop
    '';

    networking.nftables.tables.evpn-vxlan = {
      family = "ip";
      content = ''
        chain input {
          type filter hook input priority filter - 10; policy accept;
          iifname { ${nftInterfaces} } ip daddr ${cfg.vtepAddress} ip saddr { ${lib.concatStringsSep ", " cfg.remoteVteps} } udp dport 4789 accept
          ip daddr ${cfg.vtepAddress} udp dport 4789 counter drop
        }
      '';
    };

    services.frr.config = lib.mkAfter ''
      !
      ip prefix-list EVPN-TENANT seq 10 permit ${cfg.tenantPrefix}
      ip prefix-list EVPN-TENANT-HOSTS seq 10 permit ${cfg.tenantPrefix}${lib.optionalString (!lib.hasSuffix "/32" cfg.tenantPrefix) " ge 32"}
      ip prefix-list EVPN-DEFAULT seq 10 permit 0.0.0.0/0
      route-map EVPN-IN permit 10
        match evpn route-type prefix
        match ip address prefix-list EVPN-TENANT
      exit
      route-map EVPN-IN permit 20
        match evpn route-type macip
        match ip address prefix-list EVPN-TENANT-HOSTS
      exit
      route-map EVPN-OUT permit 10
        match ip address prefix-list EVPN-DEFAULT
      exit
      vrf ${vrf}
        vni ${toString cfg.l3Vni}
      exit-vrf
      !
      router bgp ${toString bgpAs}
      ${peerLines "  " newPeers (peer: [
        "neighbor ${peer} remote-as ${toString cfg.peers.${peer}}"
        "neighbor ${peer} update-source ${cfg.vtepAddress}"
      ])}
      ${lib.optionalString (cfg.ebgpMultihop != null)
        (peerLines "  " externalPeers (peer: [ "neighbor ${peer} ebgp-multihop ${toString cfg.ebgpMultihop}" ]))}
        address-family ipv4 unicast
      ${peerLines "    " newPeers (peer: [ "no neighbor ${peer} activate" ])}
        exit-address-family
        address-family l2vpn evpn
          advertise-all-vni
      ${peerLines "    " peers (peer: [
        "neighbor ${peer} activate"
        "neighbor ${peer} route-map EVPN-IN in"
        "neighbor ${peer} route-map EVPN-OUT out"
      ])}
        exit-address-family
      exit
      !
      router bgp ${toString bgpAs} vrf ${vrf}
        bgp router-id ${bgpRouterId}
      ${lib.optionalString cfg.advertiseDefault ''
        address-family ipv4 unicast
          network 0.0.0.0/0
        exit-address-family
      ''}
        address-family l2vpn evpn
          route-target both ${cfg.routeTarget}
      ${lib.optionalString cfg.advertiseDefault "    advertise ipv4 unicast route-map EVPN-OUT"}
        exit-address-family
      exit
    '';
  };
}
