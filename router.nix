# configuration.nix
{ modulesPath, config, pkgs, lib, ... }:

let
  wan = "enp1s0";
  lan = "enp2s0";
  lan2 = "enp3s0";
  lan3 = "enp1s0d1";
  bgpAs = 65000;
  bgpRouterId = "192.168.100.1";
  proxmoxPeers = {
    "10.1.0.0" = 65200;
    "10.1.0.1" = 65201;
    "10.1.0.2" = 65202;
    "10.1.0.3" = 65203;
    "10.1.0.4" = 65204;
  };
  proxmoxVteps = builtins.attrNames proxmoxPeers;
  staticPeers = {
    "192.168.100.2" = 65100;
    "172.16.0.2" = 65110;
    "10.0.1.3" = 65020;
  };
  xpass = import ./xpass-env.nix;
  xpassLocalAddress = lib.head (lib.splitString "/" xpass.xpassIPv6Prefix);
in
{
  imports = [
    ./hardware-configuration.nix
    ./snat-config.nix
    ./ssh-config.nix
    (import ./wan-security.nix { inherit wan; lanInterfaces = [ lan lan2 lan3 ]; })
    (import ./evpn.nix {
      inherit bgpAs bgpRouterId staticPeers wan;
      lanInterfaces = [ lan lan2 lan3 ];
      managementLan = { interface = lan3; network = "50-lan"; prefix = "172.16.0.0/24"; };
    })
    ./webui/configuration.nix
  ];

  services.nix-router-evpn = {
    enable = true;
    advertiseDefault = true;
    tenantPrefix = "10.2.0.0/16";
    tenantIPv6Prefix = "2001:f71:7e80:5303::/64"; # WAN DHCPv6-PD subnet ID 3
    l3Vni = 100;
    vtepAddress = "172.16.0.1";
    peers = proxmoxPeers;
    ebgpMultihop = 2;
    routeTarget = "65299:100";
  };
  # ── boot ────────────────────────────────────────────────────────────
  boot.loader.systemd-boot.enable = true;

  boot.kernelModules = [
    "tcp_bbr" "sch_cake"
    "mlx4_core" "mlx4_en" "ixgbe"
    "ip6_tunnel" "ip6tnl" "sit"
    "nf_nat" "nft_chain_nat"
  ];

  boot.kernel.sysctl = {
    "net.ipv4.ip_forward"             = 1;
    "net.ipv6.conf.all.forwarding"    = 1;
    "net.core.default_qdisc"          = "cake";
    "net.ipv4.tcp_congestion_control" = "bbr";
  };

  # ── fonts ────────────────────────────────────────────────────────────
  fonts.packages = with pkgs; [
    noto-fonts-cjk-sans dejavu_fonts ipafont kochi-substitute
  ];

  # ── networking ───────────────────────────────────────────────────────
  services.resolved.enable = true;
  networking = {
    hostName = "router";
    useNetworkd = true;
    useDHCP = false;
    nftables ={
      enable = true;
    };
    firewall = {
      enable = true;
      trustedInterfaces = [ lan lan2 lan3 ];
      # Only the contracted Xpass endpoint may deliver encapsulated IPv4.
      extraInputRules = ''
        iifname "${wan}" ip6 saddr ${xpass.xpassTunnelRemote} ip6 daddr ${xpassLocalAddress} meta l4proto 4 counter accept
      '';
    };
    enableIPv6 = true;
    networkmanager.enable = lib.mkForce false;
    nameservers = [
      "2001:4860:4860::8888"
      "8.8.8.8"
    ];
  };

  systemd.services.systemd-networkd.environment.SYSTEMD_LOG_LEVEL = "debug";

  systemd.services.ethtool-wan = {
    description = "Disable checksum offload on WAN";
    after    = [ "network-pre.target" ];
    before   = [ "systemd-networkd.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig.Type = "oneshot";
    script = ''
      ${pkgs.ethtool}/bin/ethtool -K ${wan} rx off tx off
    '';
  };

  systemd.network = {
    enable = true;
    config.dhcpV6Config.DUIDType = "link-layer";

    networks."10-wan" = {
      matchConfig.Name = wan;
      address = [ xpass.xpassIPv6Prefix];
      networkConfig = {
        Tunnel = "ip6tnl1";
        DHCP         = "ipv6";
        IPv6AcceptRA = true;
      };
      ipv6AcceptRAConfig.DHCPv6Client = "always";
      dhcpV6Config.RapidCommit = false;
    };

    networks."20-lan" = {
      matchConfig.Name = lan;
      address = [ "10.0.1.1/24" ];
      networkConfig = {
        IPv6SendRA           = true;
        DHCPPrefixDelegation = true;
      };
      dhcpPrefixDelegationConfig = {
        UplinkInterface = wan;
        SubnetId        = 1;
        Announce        = true;
      };
    };
    networks."40-lan2" = {
      matchConfig.Name = lan2;
      address = [ "192.168.100.1/30" ];
    };
    networks."50-lan" = {
      matchConfig.Name = lan3;
      address = [ "172.16.0.1/24" ];
      networkConfig = {
        IPv6SendRA           = true;
        DHCPPrefixDelegation = true;
      };
      dhcpPrefixDelegationConfig = {
        UplinkInterface = wan;
        SubnetId        = 2;
        Announce        = true;
      };
    };
    # ── IPIP6 トンネル構成 ───────────────────────────────────────────────
    netdevs."30-ip6tnl1" = {
      netdevConfig = {
        Name = "ip6tnl1";
        Kind = "ip6tnl";
      };
      tunnelConfig = {
        Remote       = xpass.xpassTunnelRemote;
        Local        = xpassLocalAddress;
        Mode         = "ipip6";
        EncapsulationLimit = "none";
      };
    };

    networks."30-ip6tnl1" = {
      matchConfig.Name = "ip6tnl1";
      address = [ xpass.xpassIPv4Fixed ];
      routes = [
        { Destination = "0.0.0.0/0"; }
      ];
    };
  };
  # ── DHCP サーバ構成 ───────────────────────────────────────────────
  services.dnsmasq = {
    enable = true;

    settings = {
      interface = "${lan3}";
      no-dhcp-interface="${wan}";
      domain-needed = true;
      dhcp-range = "172.16.0.11,172.16.0.99,12h";
      dhcp-option = [
        "option:router,172.16.0.1"
        "option:dns-server,8.8.8.8"
      ];
      port = 0;
    };
  };
  # ── BGP ───────────────────────────────────────────────────────────────
  nixpkgs.overlays = [
    (_final: prev: {
      frr = prev.frr.overrideAttrs (old: {
        patches = (old.patches or [ ]) ++ [ ./patches/frr-netlink-fdb-nexthop.patch ];
      });
    })
  ];

  services.frr = {
    bgpd.enable = true;

    config = ''
      ${lib.concatMapStringsSep "\n" (address: "ip prefix-list PROXMOX-VTEP permit ${address}/32") proxmoxVteps}
      !
      route-map ALLOW permit 10
      exit
      route-map PROXMOX-10G-IN permit 10
        match ip address prefix-list PROXMOX-VTEP
        set local-preference 200
        call ALLOW
      exit
      route-map PROXMOX-10G-IN permit 20
        call ALLOW
      exit
      !
      router bgp ${toString bgpAs}
      bgp router-id ${bgpRouterId}

      ! Static peers
      neighbor STATIC peer-group
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (peer: asn: ''
        neighbor ${peer} remote-as ${toString asn}
        neighbor ${peer} peer-group STATIC
      '') staticPeers)}
      neighbor 172.16.0.2 dont-capability-negotiate

      ! Dynamic peers
      neighbor DYNAMIC peer-group
      neighbor DYNAMIC remote-as external
      neighbor DYNAMIC local-as 65001 no-prepend replace-as

      bgp listen range 10.0.1.0/24 peer-group DYNAMIC

      address-family ipv4 unicast
        neighbor STATIC activate
        neighbor STATIC route-map ALLOW in
        neighbor STATIC route-map ALLOW out
        neighbor 172.16.0.2 route-map PROXMOX-10G-IN in

        neighbor DYNAMIC activate
        neighbor DYNAMIC route-map ALLOW in
        neighbor DYNAMIC route-map ALLOW out
        neighbor DYNAMIC attribute-unchanged next-hop

        network 0.0.0.0/0
      exit-address-family
      exit
    '';
  };
  # ── DDNS 更新サービス ────────────────────────────────────────────────
  systemd.services.xpass-ddns = {
    description = "Xpass DDNS updater";
    after  = [ "network-online.target" ];
    wants  = [ "network-online.target" ];
    serviceConfig = {
      Type             = "oneshot";
      RemainAfterExit  = false;
      LoadCredential = [ "xpass-ddns.json:/etc/nix-router/xpass-ddns.json" ];
      ExecStart = "${pkgs.python3}/bin/python ${./scripts/xpass_ddns.py}";
      DynamicUser = true;
      NoNewPrivileges = true;
      PrivateTmp = true;
      ProtectHome = true;
      ProtectSystem = "strict";
      RestrictAddressFamilies = [ "AF_UNIX" "AF_INET" "AF_INET6" ];
    };
    environment.SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
  };

  systemd.timers.xpass-ddns = {
    description = "Xpass DDNS periodic update";
    wantedBy    = [ "timers.target" ];
    timerConfig = {
      OnBootSec       = "30s";
      OnUnitActiveSec = "4min";
      Persistent      = true;
    };
  };
  services.prometheus.exporters.node = {
      enable = true;
      port = 9100;
      openFirewall = false;
  };
  services.prometheus.exporters.frr = {
    enable = true;
    listenAddress = "172.16.0.1";
    port = 9342;
    openFirewall = false;
    disabledCollectors = [ "bfd" "ospf" ];
    extraFlags = [ "--frr.socket.dir-path=/run/frr" "--collector.bgp.peer-hostnames" ];
  };

  systemd.services.prometheus-frr-exporter = {
    wants = [ "frr.service" ];
    after = [ "frr.service" ];
  };
  # ── packages ─────────────────────────────────────────────────────────
  environment.systemPackages = with pkgs; [
    nano vim git curl wget htop btop tmux prometheus python3
    tcpdump iperf3 mtr traceroute dig bind nmap ndisc6
    iproute2 nftables ethtool bridge-utils vlan conntrack-tools frr
    pciutils usbutils lm_sensors smartmontools
    sysstat iotop iftop
    zstd zip unzip
    jq yq-go
    docker docker-compose
    fastfetch ookla-speedtest arp-scan
  ];

  # ── misc ─────────────────────────────────────────────────────────────
  virtualisation.docker.enable = true;
  time.timeZone = "Asia/Tokyo";
  system.stateVersion = "26.05";
}
