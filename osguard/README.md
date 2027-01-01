# OsGuard

OsGuard (`osguard`, formerly `osctl-oomd`) restarts or stops containers that meet
configured memory, CPU and load conditions when the host shows distress.
The normal trigger is host load;
an optional RTNL watchdog can activate the same checks earlier.
[Automatic RTNL hold captures](../docs/os/osguard.md#capture-rtnl-holds-automatically)
can run independently for diagnostics without activating the restart policy.

On vpsAdminOS, enable the daemon with:

```nix
{
  osguard.enable = true;
}
```

Settings are under `osguard.settings`. The Ruby namespace is `OsGuard`;
the runit service is `osguard` and its log is `/var/log/osguard/current`.
Guarded `oomd-*` commands, `osctl_oomd` events and metrics, host-load history
and the RTNL helper lock retain their existing names and formats. Before
replacing `osctl-oomd`, follow the
[switch and rollback procedure](../docs/os/osguard.md#switch-from-osctl-oomd).
Do not run the old and new readers together, even in dry-run mode.

The daemon can restart or stop containers automatically. Install matching
sampler, watchdog and guarded daemon/client components before enabling its
optional watchdog policy. NFS cancellation and force-kill retain their existing
order; shared kernel locks can still block an action.

- [Policy, configuration, guarded actions and recovery](../docs/os/osguard.md)
- [Standalone RTNL watchdog and Prometheus metrics](../docs/os/rtnl-watchdog.md)
