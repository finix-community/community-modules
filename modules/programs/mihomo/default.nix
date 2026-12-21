{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.mihomo;
  stateDir = "/var/lib/mihomo";
  defaultConfigPath = "${stateDir}/config.yaml";

  defaultConfig = pkgs.writeText "mihomo-default-config.yaml" ''
    mixed-port: 7890
    allow-lan: false
    mode: rule
    log-level: info
    external-controller: 127.0.0.1:9090
  '';

  useDefault = cfg.configFile.text == null && cfg.configFile.source == null;
  actualConfigPath = if useDefault then defaultConfigPath else toString cfg.configFile.source;

  args = [
    "-d"
    stateDir
    "-f"
    actualConfigPath
  ]
  ++ lib.optionals (cfg.webui != null) [
    "-ext-ui"
    "${cfg.webui}"
  ]
  ++ cfg.extraOpts;
in
{
  options.programs.mihomo = {
    enable = lib.mkEnableOption "Mihomo, A rule-based proxy in Go";

    package = lib.mkPackageOption pkgs "mihomo" { };

    configFile = lib.mkOption {
      default = { };
      description = ''
        Configuration file to use. Can be either:
        - `source` pointing to a config file
        - `text` containing the literal content of the config
        If neither is set, a minimal default config with the following content:
        ```yaml
        mixed-port: 7890
        allow-lan: false
        mode: rule
        log-level: info
        external-controller: 127.0.0.1:9090
        ```
        is seeded at `${defaultConfigPath}` on system activation.
      '';
      type = lib.types.submodule (
        { config, ... }: {
          options = {
            text = lib.mkOption {
              type = lib.types.nullOr lib.types.lines;
              default = null;
              example = ''
                mixed-port: 7890
                mode: rule
              '';
              description = "Inline YAML content for the configuration.";
            };

            source = lib.mkOption {
              type = lib.types.nullOr (lib.types.either lib.types.path lib.types.str);
              default = null;
              example = "/etc/mihomo/config.yaml";
              description = "Path to the source config file.";
            };
          };

          config = {
            source = lib.mkIf (config.text != null) (
              lib.mkDefault (pkgs.writeText "mihomo-config.yaml" config.text)
            );
          };
        }
      );
    };

    webui = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = lib.literalExpression "pkgs.metacubexd";
      description = ''
        Local web interface to use.

        You can also use the following website:
        - metacubexd:
          - <https://d.metacubex.one>
          - <https://metacubex.github.io/metacubexd>
          - <https://metacubexd.pages.dev>
        - yacd:
          - <https://yacd.haishan.me>
        - clash-dashboard:
          - <https://clash.razord.top>
      '';
    };

    extraOpts = lib.mkOption {
      default = [ ];
      type = lib.types.listOf lib.types.str;
      description = "Extra command line options to use.";
    };

    priviledgedNetwork = lib.mkEnableOption ''
      Necessary capabilities for Mihomo's service for TUN mode, etc. to function properly.

      Keep in mind that you still need to enable TUN mode manually in Mihomo's configuration.
    '';
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = !(cfg.configFile.text != null && cfg.configFile.source != null);
        message = "programs.mihomo.configFile: cannot set both `text` and `source`";
      }
    ];

    boot.kernelModules = lib.mkIf cfg.priviledgedNetwork [ "tun" ];

    environment.systemPackages = [ cfg.package ];

    system.activation.scripts.mihomo.text = ''
      mkdir -p ${stateDir}
      chmod 0750 ${stateDir}
      ${lib.optionalString useDefault ''
        if [ ! -e ${defaultConfigPath} ]; then
          ${lib.getExe' pkgs.coreutils "install"} -m 0640 ${defaultConfig} ${defaultConfigPath}
        fi
      ''}
    '';

    users.users.mihomo = {
      isSystemUser = true;
      group = "mihomo";
    };
    users.groups.mihomo = { };

    finit.services.mihomo = {
      description = "mihomo proxy daemon";
      runlevel = "2345";
      user = "mihomo";
      group = "mihomo";
      capabilities = lib.mkIf cfg.priviledgedNetwork [
        "^cap_net_admin"
        "^cap_net_bind_service"
      ];
      conditions = [
        "service/syslogd/ready"
        "net/route/default"
      ];
      log = { };
      reload-signal = "none";
      command = "${lib.getExe pkgs.mihomo} ${lib.escapeShellArgs args}";
    };
  };
}
