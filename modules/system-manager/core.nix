# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/system-manager/core.nix
#
# nixpush system-manager wiring: imports the portable core
# (modules/core.nix -- the option schema, the channels.json render and
# the channel assertions) and adds only the system-manager host wiring
# on top of it: the system-wide CLI package, any registered provider
# packages, and the durable spool's tmpfiles rules and flush
# service/path/timer units. Everything the flush units and tmpfiles
# rules need is gated on at least one channel setting `durable = true`,
# exactly as the NixOS wrapper (modules/default.nix) does.
{
  lib,
  config,
  ...
}:

let
  cfg = config.nixpush;

  # Whether ANY channel opted into the on-disk spool -- gates the entire flush service/timer
  # pair and the spool directory's own tmpfiles rule below. A host with zero durable channels
  # gets NONE of that machinery rendered at all; this is the "opt-in, not a daemon for
  # everyone" line, drawn once, here.
  hasDurableChannel = lib.any (c: c.durable) (lib.attrValues cfg.channels);
  durableChannelNames = lib.attrNames (lib.filterAttrs (_: c: c.durable) cfg.channels);

  # The resolved ntfy provider package, if the ntfy provider module has
  # registered one. `or null` mirrors how the core resolves `providerExe`:
  # a core-only host (no provider imported) installs just the CLI, a
  # core+provider host installs both, exactly as NixOS and the example
  # hand-written system-manager block do.
  ntfyProviderPkg = cfg.providers.ntfy or null;
in
{
  imports = [ ../core.nix ];

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [
      cfg.package
    ]
    ++ lib.optional (ntfyProviderPkg != null) ntfyProviderPkg;

    # Everything below this point exists ONLY when at least one channel opted into
    # `durable` -- a host with no durable channels gets no spool directory, no flush
    # service, no flush timer, nothing. This is the "opt-in, never a daemon for everyone"
    # line made concrete: `nixpush-flush` is a `Type = "oneshot"` unit driven entirely by
    # its timer, the same shape nixwatch uses for each of ITS checks, never a
    # long-running process of its own.
    systemd.tmpfiles.rules = lib.mkIf hasDurableChannel (
      [ "d ${cfg.spoolDir} 0700 root root - -" ]
      ++ map (n: "d ${cfg.spoolDir}/${n} 0700 root root - -") durableChannelNames
    );

    systemd.services.nixpush-flush = lib.mkIf hasDurableChannel {
      description = "nixpush: flush every durable channel's on-disk spool";
      unitConfig.StartLimitIntervalSec = 0;
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${cfg.package}/bin/nixpush flush --transient-ok";
      };
    };

    # Flush as soon as something is spooled: a path unit on every durable channel's spool directory
    # (`PathChanged` fires when an entry is created in it), so a page does not wait for the timer. The
    # directories exist from boot (tmpfiles above) so the watch is armed before the first message. The timer
    # below stays as the backstop (retry of a transient failure, anything spooled while the host was
    # down). The start limit is off: a burst of spooled messages must not trip the path unit.
    systemd.paths.nixpush-flush = lib.mkIf hasDurableChannel {
      description = "nixpush: flush as soon as a durable channel's spool changes";
      wantedBy = [ "multi-user.target" ];
      unitConfig.StartLimitIntervalSec = 0;
      pathConfig = {
        PathChanged = map (n: "${cfg.spoolDir}/${n}") durableChannelNames;
        Unit = "nixpush-flush.service";
      };
    };

    systemd.timers.nixpush-flush = lib.mkIf hasDurableChannel {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        # Fires promptly after boot too -- this is what "surviving a host restart" actually
        # means in practice: whatever was still spooled when the host went down gets a real
        # delivery attempt again soon after it comes back, not only `flushInterval` later.
        OnBootSec = "10s";
        # A timer that is (re)started after boot -- every activation that touches it, e.g. a
        # `switch-to-configuration` -- has already passed OnBootSec, and OnUnitActiveSec counts
        # from the last run of the UNIT, which never happened: such a timer sits "active
        # (elapsed)" for ever and nothing is flushed (pages pile up in the spool).
        # OnActiveSec counts from the activation of the timer itself, so it always re-arms.
        OnActiveSec = cfg.flushInterval;
        OnUnitActiveSec = cfg.flushInterval;
        # Catches up a missed tick across a period the HOST itself was down, same as
        # nixwatch's own timers -- a spool that survives a restart is only half the
        # guarantee if the timer that's supposed to drain it doesn't reliably fire again
        # once it's back.
        Persistent = true;
      };
    };
  };
}
