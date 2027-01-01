# nixos-graft

Runs services from NixOS modules on finix.

```nix
nixosGraft = {
  enable = true;
  config = {
    services.miniflux = {
      enable = true;
      adminCredentialsFile = "/etc/miniflux-admin";
    };
  };
};
```

`nixosGraft.config` is evaluated as its own NixOS system, alongside one with nothing
configured. What it adds is translated:

| NixOS | finix |
| --- | --- |
| `systemd.services`, long-running | `finit.services` |
| `systemd.services`, `Type=oneshot` | `finit.tasks` |
| `systemd.timers` (and `startAt`) | `providers.scheduler.tasks` |
| `systemd.tmpfiles.rules`, `.settings`, `StateDirectory=` and friends | `finit.tmpfiles.rules` |
| `users.users`, `users.groups`, `DynamicUser=` | `users.users`, `users.groups` |
| `environment.etc`, except `pam.d/` | `environment.etc` |
| `environment.systemPackages` | `environment.systemPackages` |
| `networking.firewall` ports | `providers.firewall` |
| `services.dbus.packages`, except NixOS's system profile | `services.dbus.packages` |
| `security.wrappers` | `security.wrappers` |

## How services translate

- Only services something starts: wanted by a target reached at boot, pulled in by one that
  is, or run by a timer. Socket-, D-Bus- and path-activated services, and those wanted only by
  sleep, shutdown or rescue targets, are left out with a warning.
- `after` becomes `conditions`: `service/<name>/ready` for a service, `task/<name>/success` for
  a oneshot. Targets stand for the services they pull in. `network-online.target` becomes
  `net/route/default`. Every stanza waits for `syslogd` when there is one.
- Conditions are live: when one drops, for example because postgresql restarts, finit stops
  what waits on it and starts it again once the condition holds. This is close to systemd's
  `Requires=`, and stricter than `Wants=`.
- `ExecStartPre`, `ExecStart`, `EnvironmentFile`, `WorkingDirectory` and `UMask` become one
  script. A service `exec`s its `ExecStart`.
- `Type=notify` becomes `notify = "systemd"`, `Type=forking` becomes `type = "forking"` with
  its `PIDFile`.
- `ExecReload` and `ExecStop` become `exec-reload` and `exec-stop`, with `$MAINPID` set by
  finit. finit runs them as root. A service without `ExecReload` gets `nohup`, so a change
  restarts it instead of sending `SIGHUP`.
- `AmbientCapabilities` becomes `capabilities`, `SupplementaryGroups` becomes
  `extra-groups`, `TimeoutStopSec` becomes `stop-timeout` (at most 300 s), `KillSignal`
  becomes `stop-signal`.
- `Limit*` become `rlimit`, all but `LimitNICE` and `LimitRTTIME`.
- `MemoryMax`, `MemoryHigh`, `MemoryLow`, `MemoryMin`, `MemorySwapMax`, `TasksMax`,
  `CPUWeight`, `CPUQuota` and `IOWeight` set the matching files of the service's own cgroup
  (`memory.max`, `pids.max`, `cpu.max`, ...). Percentages of memory or tasks don't translate.
- `Restart=no` becomes `restart-max = 0`, `Restart=always` becomes `restart-max = -1`, and
  `RestartSec` becomes `restart-sec`. Otherwise finit restarts a crashed service up to 10
  times.
- `path` becomes the stanza's `path`, without systemd. A timer's task has no environment of
  its own, so its script exports the service's environment and `PATH`.
- Output goes to syslog (`log = { }`).
- Specifiers with a fixed meaning outside systemd (`%n`, `%S`, `%h`, ...) are expanded. Any
  other is named in a warning.
- tmpfiles rules pass through unchanged: finit reads tmpfiles.d(5) itself.
- `StateDirectory=` and friends become tmpfiles rules, and their paths are set in
  `$STATE_DIRECTORY`, `$RUNTIME_DIRECTORY`, ... as systemd does.
- `DynamicUser=` becomes a static system user named after the service.
- Every setting that is dropped is named in a warning, as is every value that can't be
  expressed (an unparseable time span, `Type=dbus`, a `KillSignal` number). That includes
  systemd's sandboxing, which finit has none of: a grafted service runs with less isolation
  than on NixOS. Only settings without effect here (`Standard*`, `Syslog*`, `NotifyAccess`,
  ...) are dropped quietly.

## Limits

- Ports opened for one interface (`networking.firewall.interfaces.<name>`) stay closed:
  finix's firewall has no per-interface ports.
- A service finix has a module for, enabled both there and here, makes the evaluation fail
  on conflicting finit stanzas. A warning points out services finix has natively, when its
  module is imported.
- Units NixOS already has with nothing configured are not translated, even if this
  configuration changes them.
- `ExecStartPost` on a service, socket units and `LoadCredential` are not supported.
- `restartIfChanged = false` is not translated.
- PAM and polkit belong to finix. NixOS PAM services are left out and named in a warning;
  define them in `security.pam.services`. A configuration that enables polkit gets a warning
  to enable finix's `services.polkit`, and its `security.polkit.extraConfig` is left out.
- `systemd.user.services` are not translated: finit has no user session to run them in.
- A unit defined only by a unit file in `systemd.packages`, with neither `ExecStart` nor
  `Type` set in Nix, is left out: the unit file is not read.
- Timers translate only for the intervals `providers.scheduler` has (`daily`, `hourly`, ...).
