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
| `environment.etc` | `environment.etc` |
| `environment.systemPackages` | `environment.systemPackages` |
| `services.dbus.packages` | `services.dbus.packages` |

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
  finit. finit runs them as root. A service without `ExecReload` gets
  `reload-signal = "none"`, so a change restarts it instead of sending `SIGHUP`.
- `AmbientCapabilities` becomes `capabilities`, `LimitNOFILE` becomes `rlimit`,
  `SupplementaryGroups` becomes `extra-groups`, `TimeoutStopSec` becomes `stop-timeout`,
  `KillSignal` becomes `stop-signal`.
- `path` becomes the stanza's `path`, without systemd. A timer's task has no environment of
  its own, so its script exports the service's environment and `PATH`.
- Output goes to syslog (`log = { }`).
- Specifiers with a fixed meaning outside systemd (`%n`, `%S`, `%h`, ...) are expanded. Any
  other is named in a warning.
- tmpfiles rules pass through unchanged: finit reads tmpfiles.d(5) itself.
- `StateDirectory=` and friends become tmpfiles rules, and their paths are set in
  `$STATE_DIRECTORY`, `$RUNTIME_DIRECTORY`, ... as systemd does.
- `DynamicUser=` becomes a static system user named after the service.
- Sandboxing, resource limits and restart policy are dropped silently. Any other setting it
  does not know is named in a warning.

## Limits

- Units NixOS already has with nothing configured are not translated, even if this
  configuration changes them.
- `ExecStartPost` on a service, socket units and `LoadCredential` are not supported.
- `restartIfChanged = false` is not translated.
- Timers translate only for the intervals `providers.scheduler` has (`daily`, `hourly`, ...).
- A unit name shared with a finix module conflicts. Enable a service in one place only.
