# Runs NixOS service modules on finix.
#
# The NixOS configuration is evaluated on its own, as a real NixOS system, rather than imported
# here: finix declares some of the same options (`systemd.*`, `users.*`) with other types, and
# NixOS modules read options finix does not have. What that evaluation adds over a NixOS with
# nothing configured is translated into finit stanzas. See README.md for what translates.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nixosGraft;

  evalNixos =
    modules:
    import (pkgs.path + "/nixos/lib/eval-config.nix") {
      inherit lib pkgs;
      inherit (pkgs.stdenv.hostPlatform) system;
      modules = [
        {
          # no bootloader, kernel or filesystems to configure
          boot.isContainer = true;
          networking.hostName = lib.mkDefault config.networking.hostName;
          system.stateVersion = lib.mkDefault lib.trivial.release;
        }
      ]
      ++ modules;
    };

  nixosEval = evalNixos [ cfg.config ];
  nixos = nixosEval.config;
  baseline = (evalNixos [ ]).config;

  # entries the configuration added
  added = attrs: base: lib.filterAttrs (name: _: !(base ? ${name})) attrs;

  # ---- systemd.services ----

  get =
    service: key: default:
    service.serviceConfig.${key} or default;

  # A systemd list setting. An empty string resets the list in systemd, so it is dropped.
  getList = service: key: lib.filter (v: v != "") (lib.toList (get service key [ ]));

  # A systemd list setting whose entries may hold several space-separated values
  getWords =
    service: key: lib.filter (w: w != "") (lib.concatMap (lib.splitString " ") (getList service key));

  # The leading flags of an Exec*= line: `-` ignores failure, `+` and `!` skip privilege
  # dropping, `@` replaces argv[0].
  flagsOf = line: lib.head (builtins.match "([-@:+!]*).*" (lib.head (lib.splitString "\n" line)));
  stripFlags = line: lib.substring (lib.stringLength (flagsOf line)) (lib.stringLength line) line;

  # systemd's specifiers, for the ones that have a fixed meaning outside systemd
  specifiersOf =
    name: service:
    let
      user = userOf name service;
    in
    {
      "%%" = "%";
      "%n" = "${name}.service";
      "%N" = name;
      "%p" = name;
      "%t" = "/run";
      "%S" = "/var/lib";
      "%C" = "/var/cache";
      "%L" = "/var/log";
      "%E" = "/etc";
      "%T" = "/tmp";
      "%V" = "/var/tmp";
      "%h" = if user == null then "/root" else nixos.users.users.${user}.home or "/var/empty";
      "%u" = if user == null then "root" else user;
    };

  expand =
    name: service: s:
    let
      specifiers = specifiersOf name service;
    in
    builtins.replaceStrings (lib.attrNames specifiers) (lib.attrValues specifiers) s;

  unknownSpecifiersIn =
    name: service: s:
    lib.subtractLists (lib.attrNames (specifiersOf name service)) (
      lib.concatMap lib.toList (lib.filter lib.isList (builtins.split "(%.)" (toString s)))
    );

  # systemd reads `$$` as a literal `$`; the shell would expand it to its PID
  commandOf =
    name: service: line:
    builtins.replaceStrings [ "$$" ] [ "\\$" ] (expand name service (stripFlags line));

  shellLine =
    name: service: line:
    let
      command = commandOf name service line;
    in
    if lib.hasInfix "-" (flagsOf line) then "${command} || true" else command;

  typeOf =
    service: get service "Type" (if getList service "ExecStart" == [ ] then "oneshot" else "simple");

  kindOf = service: if typeOf service == "oneshot" then "task" else "service";

  userOf = name: service: get service "User" (if get service "DynamicUser" false then name else null);

  groupOf =
    name: service:
    get service "Group" (if get service "DynamicUser" false then userOf name service else null);

  # A systemd time span in seconds, for the simple forms. `null` for none or anything else.
  seconds =
    value:
    let
      m = builtins.match " *([0-9]+) *(s|sec|m|min|h)? *" (toString value);
      n = lib.toInt (lib.elemAt m 0);
      unit = lib.elemAt m 1;
      scale = {
        s = 1;
        sec = 1;
        m = 60;
        min = 60;
        h = 3600;
      };
    in
    if value == null || m == null || n == 0 then
      null
    else
      n * scale.${if unit == null then "s" else unit};

  # The commands a unit runs, as one script: environment files, umask, working directory,
  # ExecStartPre, then ExecStart. A service execs its ExecStart so finit sees it.
  # A scheduler `job` has no environment of its own, so its script exports the unit's.
  scriptOf =
    name: service: kind:
    let
      exports = lib.optionals (kind == "job") (
        lib.mapAttrsToList (k: v: "export ${lib.toShellVar k v}") (
          environmentOf service // { PATH = lib.makeBinPath (pathOf service); }
        )
      );
      line = shellLine name service;
      envFile =
        file:
        let
          path = expand name service (stripFlags file);
          source = "set -a; . ${lib.escapeShellArg path}; set +a";
        in
        if lib.hasInfix "-" (flagsOf file) then
          "if [ -r ${lib.escapeShellArg path} ]; then ${source}; fi"
        else
          source;
      umask = get service "UMask" null;
      workDir = get service "WorkingDirectory" null;
      start = getList service "ExecStart";
    in
    pkgs.writeShellScript "${name}-${kind}" (
      lib.concatLines (
        [ "set -e" ]
        ++ exports
        ++ map envFile (getList service "EnvironmentFile")
        ++ lib.optional (umask != null) "umask ${toString umask}"
        ++ lib.optional (workDir != null) (
          let
            dir = lib.removePrefix "~" (stripFlags workDir);
          in
          "cd ${if dir == "" then "\"$HOME\"" else lib.escapeShellArg (expand name service dir)}"
        )
        ++ map line (getList service "ExecStartPre")
        ++ (
          if kind == "service" then
            [ "exec ${commandOf name service (lib.last start)}" ]
          else
            map line (start ++ getList service "ExecStartPost")
        )
      )
    );

  # ExecReload and ExecStop, which finit runs with `$MAINPID` set
  linesScriptOf =
    name: service: key:
    let
      lines = getList service key;
    in
    if lines == [ ] then
      null
    else
      toString (
        pkgs.writeShellScript "${name}-${lib.toLower key}" ''
          set -e
          ${lib.concatMapStringsSep "\n" (shellLine name service) lines}
        ''
      );

  readinessOf =
    service:
    let
      pidFile = get service "PIDFile" null;
    in
    {
      notify.notify = "systemd";
      notify-reload.notify = "systemd";
      forking = {
        type = "forking";
      }
      // lib.optionalAttrs (pidFile != null) { pidfile = pidFile; };
    }
    .${typeOf service} or {
      notify = "none";
    };

  # AmbientCapabilities=, in finit's spelling: `^` marks an ambient capability
  capabilitiesOf =
    service:
    map (c: "^${lib.toLower c}") (
      lib.filter (c: !(lib.hasPrefix "~" c)) (getWords service "AmbientCapabilities")
    );

  # LimitNOFILE=, as `value` or `soft:hard`
  rlimitOf =
    service:
    let
      value = get service "LimitNOFILE" null;
      limit = v: if v == "infinity" then "unlimited" else lib.toInt v;
      parts = lib.splitString ":" (toString value);
    in
    if value == null then
      null
    else if lib.length parts == 2 then
      {
        nofile = {
          soft = limit (lib.head parts);
          hard = limit (lib.last parts);
        };
      }
    else
      { nofile = limit (toString value); };

  # each setting's base directory and the variable systemd announces its paths in
  directoryKinds = {
    StateDirectory = {
      base = "/var/lib";
      variable = "STATE_DIRECTORY";
    };
    RuntimeDirectory = {
      base = "/run";
      variable = "RUNTIME_DIRECTORY";
    };
    CacheDirectory = {
      base = "/var/cache";
      variable = "CACHE_DIRECTORY";
    };
    LogsDirectory = {
      base = "/var/log";
      variable = "LOGS_DIRECTORY";
    };
    ConfigurationDirectory = {
      base = "/etc";
      variable = "CONFIGURATION_DIRECTORY";
    };
  };

  # `source:destination` makes a symlink in newer systemd; the source is the directory
  directoryPathsOf =
    service: kind:
    map (entry: "${directoryKinds.${kind}.base}/${lib.head (lib.splitString ":" entry)}") (
      getWords service kind
    );

  # StateDirectory= and friends, as tmpfiles rules
  directoriesOf =
    name: service:
    lib.concatLists (
      lib.mapAttrsToList (
        kind: _:
        let
          owner = v: if kind == "ConfigurationDirectory" || v == null then "-" else v;
        in
        map (
          path:
          lib.concatStringsSep " " [
            "d"
            path
            (toString (get service "${kind}Mode" "0755"))
            (owner (userOf name service))
            (owner (groupOf name service))
            "-"
          ]
        ) (directoryPathsOf service kind)
      ) directoryKinds
    );

  # `$STATE_DIRECTORY` and friends, which systemd sets and NixOS modules read
  directoryVariablesOf =
    service:
    lib.concatMapAttrs (
      kind:
      { variable, ... }:
      let
        paths = directoryPathsOf service kind;
      in
      lib.optionalAttrs (paths != [ ]) { ${variable} = lib.concatStringsSep ":" paths; }
    ) directoryKinds;

  # NixOS renders `path` into `environment.PATH`; the stanza takes `path` itself instead
  environmentOf =
    service:
    directoryVariablesOf service
    // lib.mapAttrs (_: toString) (
      lib.filterAttrs (_: v: v != null) (removeAttrs service.environment [ "PATH" ])
    )
    // lib.listToAttrs (
      map (
        assignment:
        let
          parts = lib.splitString "=" (lib.removePrefix "\"" (lib.removeSuffix "\"" assignment));
        in
        lib.nameValuePair (lib.head parts) (lib.concatStringsSep "=" (lib.tail parts))
      ) (getList service "Environment")
    );

  # NixOS's default path ends in systemd, whose tools have nothing to talk to here
  pathOf = service: lib.remove nixos.systemd.package service.path;

  # Template units (`foo@.service`) are instantiated by something else in NixOS, and have no
  # instance here.
  candidates = lib.filterAttrs (name: service: service.enable && !(lib.hasInfix "@" name)) (
    added nixos.systemd.services baseline.systemd.services
  );

  targets = lib.filterAttrs (_: target: target.enable) (
    added nixos.systemd.targets baseline.systemd.targets
  );

  # what a unit asks to be pulled in by
  pullers = unit: unit.wantedBy ++ unit.requiredBy ++ unit.upheldBy or [ ];

  # targets systemd reaches on sleep, shutdown or rescue, never on a normal boot
  nonBootTargets = [
    "sleep.target"
    "suspend.target"
    "hibernate.target"
    "hybrid-sleep.target"
    "suspend-then-hibernate.target"
    "shutdown.target"
    "halt.target"
    "poweroff.target"
    "reboot.target"
    "kexec.target"
    "final.target"
    "umount.target"
    "rescue.target"
    "emergency.target"
  ];

  bootPullers = unit: lib.subtractLists nonBootTargets (pullers unit);

  # Unit names as the services they stand for. A target stands for what it pulls in and what
  # asks to be pulled in by it, as systemd orders a target after those.
  servicesOf =
    units:
    let
      membersOf =
        name:
        let
          target = targets.${name};
          by =
            attrs: suffix:
            lib.mapAttrsToList (n: _: "${n}${suffix}") (
              lib.filterAttrs (_: unit: lib.elem "${name}.target" (pullers unit)) attrs
            );
        in
        target.requires ++ target.wants ++ by candidates ".service" ++ by targets ".target";
      names = map (x: x.key) (
        builtins.genericClosure {
          startSet = map (key: { inherit key; }) units;
          operator =
            { key }:
            let
              name = lib.removeSuffix ".target" key;
            in
            lib.optionals (lib.hasSuffix ".target" key && targets ? ${name}) (
              map (key: { inherit key; }) (membersOf name)
            );
        }
      );
    in
    map (lib.removeSuffix ".service") (lib.filter (lib.hasSuffix ".service") names);

  # systemd separates pulling a unit in from ordering against it; a finit condition is both.
  # `after` gives the order, and the pulling decides only which services are translated.
  pulls = service: servicesOf (service.requires ++ service.wants ++ service.bindsTo);
  orderedAfter = service: servicesOf service.after;

  # Timers, by the service they start. NixOS turns `startAt` into a timer too.
  timers = lib.mapAttrs' (
    name: timer:
    lib.nameValuePair (lib.removeSuffix ".service" (timer.timerConfig.Unit or "${name}.service")) timer
  ) (lib.filterAttrs (_: timer: timer.enable) (added nixos.systemd.timers baseline.systemd.timers));

  # timer-started services become scheduled tasks rather than stanzas
  scheduled = lib.filterAttrs (name: _: timers ? ${name}) candidates;

  # wanted by a target reached at boot: multi-user.target, or one of this configuration's own
  started =
    lib.attrNames (lib.filterAttrs (_: service: bootPullers service != [ ]) candidates)
    ++ servicesOf (
      lib.mapAttrsToList (name: _: "${name}.target") (
        lib.filterAttrs (_: t: bootPullers t != [ ]) targets
      )
    );

  # what started units pull in, transitively, if this configuration defines it
  translated = lib.genAttrs (map (x: x.key) (
    builtins.genericClosure {
      startSet = map (key: { inherit key; }) (
        lib.filter (n: candidates ? ${n} && !(scheduled ? ${n})) started
      );
      operator =
        { key }:
        map (key: { inherit key; }) (
          lib.filter (n: candidates ? ${n} && !(scheduled ? ${n})) (pulls candidates.${key})
        );
    }
  )) (name: candidates.${name});

  # not started by anything here: socket-, D-Bus- or path-activated, or wanted only by a target
  # that is not reached at boot
  skipped = lib.attrNames (
    removeAttrs candidates (lib.attrNames translated ++ lib.attrNames scheduled)
  );

  # The condition finit asserts once a unit is up. Conditions are live: when one drops, finit
  # stops what waits on it, much as systemd's Requires= does.
  conditionOf =
    name:
    if translated ? ${name} then
      if kindOf translated.${name} == "service" then "service/${name}/ready" else "task/${name}/success"
    else if config.finit.services ? ${name} then
      "service/${name}/ready"
    else if config.finit.tasks ? ${name} then
      "task/${name}/success"
    else
      null;

  conditionsOf =
    name: service:
    lib.filter (c: c != null) (map conditionOf (lib.unique (lib.remove name (orderedAfter service))))
    ++ lib.optional (lib.elem "network-online.target" service.after) "net/route/default"
    ++ lib.optional (config.finit.services ? syslogd) "service/syslogd/ready"
    # On a switch, finit may start a new unit before tmpfiles-setup has made its directories.
    # A service is retried; a oneshot is not, so it waits.
    ++ lib.optional (
      kindOf service == "task" && directoriesOf name service != [ ]
    ) "task/tmpfiles-setup/success";

  stanzaOf =
    name: service:
    let
      kind = kindOf service;
      capabilities = capabilitiesOf service;
      reload = linesScriptOf name service "ExecReload";
      stopTimeout = seconds (get service "TimeoutStopSec" (get service "TimeoutSec" null));
    in
    {
      description = if service.description != "" then service.description else name;
      user = userOf name service;
      group = groupOf name service;
      extra-groups = lib.mkIf (getWords service "SupplementaryGroups" != [ ]) (
        getWords service "SupplementaryGroups"
      );
      environment = environmentOf service;
      path = pathOf service;
      conditions = conditionsOf name service;
      capabilities = lib.mkIf (capabilities != [ ]) capabilities;
      rlimit = rlimitOf service;
      log = { };
      command = toString (scriptOf name service kind);
      reload-triggers = map toString (service.restartTriggers ++ service.reloadTriggers);
    }
    // lib.optionalAttrs (kind == "service") (
      readinessOf service
      // {
        exec-reload = reload;
        # without ExecReload, finit's SIGHUP would end most daemons
        reload-signal = lib.mkIf (reload == null) "none";
        exec-stop = linesScriptOf name service "ExecStop";
        stop-timeout = if stopTimeout == null then null else lib.min 300 stopTimeout;
        stop-signal = lib.mkIf (service.serviceConfig ? KillSignal) (
          toString service.serviceConfig.KillSignal
        );
      }
    );

  # OnCalendar= values for the intervals providers.scheduler has
  intervals = {
    minutely = "minutely";
    hourly = "hourly";
    daily = "daily";
    weekly = "weekly";
    monthly = "monthly";
    "*:0/5" = "5m";
    "*:0/15" = "15m";
    "*:0/30" = "30m";
  };

  calendarOf = name: lib.toList (timers.${name}.timerConfig.OnCalendar or [ ]);

  intervalOf =
    name:
    let
      calendar = calendarOf name;
    in
    if lib.length calendar == 1 then intervals.${lib.head calendar} or null else null;

  # ---- what is translated, and what is not ----

  handledKeys = [
    "Type"
    "ExecStart"
    "ExecStartPre"
    "ExecStartPost"
    "ExecReload"
    "ExecStop"
    "User"
    "Group"
    "DynamicUser"
    "SupplementaryGroups"
    "AmbientCapabilities"
    "Environment"
    "EnvironmentFile"
    "WorkingDirectory"
    "UMask"
    "LimitNOFILE"
    "PIDFile"
    "TimeoutSec"
    "TimeoutStartSec"
    "TimeoutStopSec"
    "RemainAfterExit"
    "BusName"
  ]
  ++ lib.concatMap (k: [
    k
    "${k}Mode"
  ]) (lib.attrNames directoryKinds);

  # Sandboxing, resource control and restart policy: dropped without a warning, since the
  # service runs without them and every NixOS module sets some.
  ignoredPrefixes = [
    "Protect"
    "Private"
    "Restrict"
    "SystemCall"
    "NoNewPrivileges"
    "LockPersonality"
    "MemoryDenyWriteExecute"
    "CapabilityBoundingSet"
    "Device"
    "ReadWritePaths"
    "ReadOnlyPaths"
    "InaccessiblePaths"
    "ProcSubset"
    "RemoveIPC"
    "KeyringMode"
    "IPAddress"
    "Slice"
    "CPU"
    "Memory"
    "IO"
    "Tasks"
    "Limit"
    "Restart"
    "StartLimit"
    "Kill"
    "SuccessExitStatus"
    "Standard"
    "SyslogIdentifier"
    "Nice"
    "OOMScoreAdjust"
    "Delegate"
    "NotifyAccess"
    "Watchdog"
    "UtmpIdentifier"
    "RuntimeDirectoryPreserve"
    "MountAPIVFS"
  ];

  unsupportedOf =
    name: service:
    let
      keys = lib.filter (
        k: !(lib.elem k handledKeys) && !(lib.any (p: lib.hasPrefix p k) ignoredPrefixes)
      ) (lib.attrNames service.serviceConfig);
      privileged = lib.filter (l: lib.hasInfix "+" (flagsOf l) || lib.hasInfix "!" (flagsOf l)) (
        getList service "ExecStartPre" ++ getList service "ExecStart" ++ getList service "ExecStartPost"
      );
      unknownSpecifiers = lib.unique (
        lib.concatMap (unknownSpecifiersIn name service) (
          lib.concatMap (getList service) [
            "ExecStartPre"
            "ExecStart"
            "ExecStartPost"
            "ExecReload"
            "ExecStop"
            "EnvironmentFile"
            "WorkingDirectory"
          ]
        )
      );
    in
    lib.optional (keys != [ ]) "ignores ${lib.concatStringsSep ", " keys}"
    ++ lib.optional (
      unknownSpecifiers != [ ]
    ) "leaves systemd specifiers unexpanded: ${lib.concatStringsSep ", " unknownSpecifiers}"
    ++ lib.optional (
      typeOf service != "oneshot" && getList service "ExecStartPost" != [ ]
    ) "does not run ExecStartPost"
    ++ lib.optional (privileged != [ ]) "runs `+`/`!` commands as the unit's user, not root"
    ++ lib.optional (lib.any (lib.hasPrefix "~") (getWords service "AmbientCapabilities")) "ignores inverted (`~`) AmbientCapabilities"
    ++ lib.optional (
      !service.restartIfChanged
    ) "is restarted when it changes: restartIfChanged = false is not translated";

  warnings =
    lib.concatLists (
      lib.mapAttrsToList (
        name: service: map (w: "nixosGraft: ${name} ${w}") (unsupportedOf name service)
      ) (translated // scheduled)
    )
    ++ lib.optional (skipped != [ ]) ''
      nixosGraft: not started at boot by anything finix can translate (socket-, D-Bus- or path-activated, or wanted only by sleep, shutdown or rescue targets), so left out: ${lib.concatStringsSep ", " skipped}
    ''
    ++ lib.mapAttrsToList (name: _: ''
      nixosGraft: ${name} runs on a timer providers.scheduler has no interval for (OnCalendar `${toString (calendarOf name)}`); left out
    '') (lib.filterAttrs (name: _: intervalOf name == null) scheduled)
    ++ lib.optional (added nixos.systemd.sockets baseline.systemd.sockets != { }) ''
      nixosGraft: socket units are not translated: ${lib.concatStringsSep ", " (lib.attrNames (added nixos.systemd.sockets baseline.systemd.sockets))}
    ''
    ++ map (w: "nixosGraft: ${w}") (lib.subtractLists baseline.warnings nixos.warnings);

  failedAssertions = c: map (a: a.message) (lib.filter (a: !a.assertion) c.assertions);

  # ---- users ----

  # DynamicUser= gets a static system user of the same name
  dynamicUsers = lib.filterAttrs (_: service: get service "DynamicUser" false) translated;

  userOptions =
    user:
    lib.filterAttrs (_: v: v != null && v != "") {
      inherit (user)
        isSystemUser
        isNormalUser
        uid
        group
        extraGroups
        home
        createHome
        description
        ;
    };

  # ---- tmpfiles ----

  # finit reads tmpfiles.d(5) itself, so rules pass through as lines
  settingsLines = lib.concatLists (
    lib.mapAttrsToList (
      _: paths:
      lib.concatLists (
        lib.mapAttrsToList (
          path: types:
          lib.mapAttrsToList (
            type: rule:
            lib.concatStringsSep " " [
              type
              path
              (rule.mode or "-")
              (rule.user or "-")
              (rule.group or "-")
              (rule.age or "-")
              (rule.argument or "")
            ]
          ) types
        ) paths
      )
    ) (added nixos.systemd.tmpfiles.settings baseline.systemd.tmpfiles.settings)
  );
in
{
  options.nixosGraft = {
    enable = lib.mkEnableOption "running services from NixOS modules";

    config = lib.mkOption {
      type = lib.types.deferredModule;
      default = { };
      example = lib.literalExpression ''
        {
          services.ntfy-sh = {
            enable = true;
            settings.base-url = "https://ntfy.example.org";
          };
        }
      '';
      description = ''
        NixOS configuration whose services run on this system.

        It is evaluated as a NixOS system of its own, with every NixOS module available. What
        it adds to NixOS's defaults is translated: systemd services, users and groups, `/etc`
        entries, tmpfiles rules, packages and D-Bus packages. Everything else, such as
        firewall ports or kernel modules, is ignored. Sandboxing is dropped.
      '';
    };

    evaluation = lib.mkOption {
      type = lib.types.raw;
      readOnly = true;
      description = ''
        The NixOS evaluation of {option}`nixosGraft.config`, for inspection.
      '';
    };
  };

  config = lib.mkMerge [
    { nixosGraft.evaluation = nixosEval; }

    (lib.mkIf cfg.enable {
      inherit warnings;

      assertions = map (message: {
        assertion = false;
        message = "nixosGraft: ${message}";
      }) (lib.subtractLists (failedAssertions baseline) (failedAssertions nixos));

      finit.services = lib.mapAttrs stanzaOf (
        lib.filterAttrs (_: service: kindOf service == "service") translated
      );

      finit.tasks = lib.mapAttrs stanzaOf (
        lib.filterAttrs (_: service: kindOf service == "task") translated
      );

      providers.scheduler.tasks = lib.mapAttrs (name: service: {
        interval = intervalOf name;
        command = toString (scriptOf name service "job");
        user = userOf name service;
        persistent = lib.elem (toString (timers.${name}.timerConfig.Persistent or false)) [
          "1"
          "true"
          "yes"
        ];
        randomDelay = timers.${name}.timerConfig.RandomizedDelaySec or null != null;
      }) (lib.filterAttrs (name: _: intervalOf name != null) scheduled);

      finit.tmpfiles.rules =
        lib.filter (line: builtins.match "[[:space:]]*(#.*)?" line == null) (
          lib.subtractLists baseline.systemd.tmpfiles.rules nixos.systemd.tmpfiles.rules
        )
        ++ settingsLines
        ++ lib.concatLists (lib.mapAttrsToList directoriesOf (translated // scheduled));

      users.users =
        lib.mapAttrs (_: userOptions) (added nixos.users.users baseline.users.users)
        // lib.mapAttrs' (
          name: service:
          lib.nameValuePair (userOf name service) {
            isSystemUser = true;
            group = groupOf name service;
          }
        ) (lib.filterAttrs (name: s: !(nixos.users.users ? ${userOf name s})) dynamicUsers);

      users.groups =
        lib.mapAttrs (
          _: group:
          lib.filterAttrs (_: v: v != null && v != [ ]) {
            inherit (group) gid members;
          }
        ) (added nixos.users.groups baseline.users.groups)
        // lib.mapAttrs' (name: service: lib.nameValuePair (groupOf name service) { }) (
          lib.filterAttrs (name: s: !(nixos.users.groups ? ${groupOf name s})) dynamicUsers
        );

      environment.etc = lib.mapAttrs (
        _: entry:
        {
          inherit (entry) source target mode;
        }
        // lib.optionalAttrs (entry.mode != "symlink") {
          inherit (entry) user group;
        }
      ) (lib.filterAttrs (_: e: e.enable) (added nixos.environment.etc baseline.environment.etc));

      environment.systemPackages = lib.subtractLists baseline.environment.systemPackages nixos.environment.systemPackages;

      services.dbus.packages = lib.subtractLists baseline.services.dbus.packages nixos.services.dbus.packages;
    })
  ];
}
