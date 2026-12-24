# SPDX-License-Identifier: MIT OR Apache-2.0
# checks/system-manager.nix
#
# Composed system-manager evaluation for the nixpush system-manager
# modules: evaluates a host importing `systemManagerModules.default`
# through `lib.nixosSystem` (the compatible evaluator NixOS's own
# harness provides; Nix's flake schema checks only that
# `systemManagerModules` are functions, so the real shapes are proven
# here by evaluation) and asserts byte-identical renders against the
# NixOS module for the identical synthetic config, plus the flush-unit
# and package-membership guarantees. Returns assertion-style results
# (name/ok/detail) folded into `eval-tests` by checks/default.nix, so
# the existing `eval-tests` check proves the whole surface.
{
  lib,
  nixpkgs,
  system,
  nixpushDefaultModule,
  nixpushSystemManagerCoreModule,
  nixpushSystemManagerDefaultModule,
}:

let
  bareStubs = {
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "none";
      fsType = "tmpfs";
    };
    system.stateVersion = "25.05";
  };

  synthetic = {
    nixpush.enable = true;
    nixpush.ntfy.enable = true;
    nixpush.channels.a = {
      provider = "ntfy";
      settings.topic = "example-a";
    };
    nixpush.channels.b = {
      provider = "ntfy";
      settings.topic = "example-b";
      durable = true;
      fallback = "a";
    };
  };

  coreOnlySynthetic = {
    nixpush.enable = true;
  };

  # Evaluate a host through the NixOS evaluator with the given modules
  # plus stubs and the synthetic config. Returns the host `config`.
  evalHost =
    modules:
    (lib.nixosSystem {
      inherit system;
      modules = modules ++ [ bareStubs ];
    }).config;

  nixosCfg = evalHost [
    nixpushDefaultModule
    synthetic
  ];
  smCfg = evalHost [
    nixpushSystemManagerDefaultModule
    synthetic
  ];
  smCoreCfg = evalHost [
    nixpushSystemManagerCoreModule
    coreOnlySynthetic
  ];

  drvPath = pkg: builtins.unsafeDiscardStringContext pkg.drvPath;
  pkgNames = cfg: map (p: p.name) cfg.environment.systemPackages;

  check = name: ok: detail: { inherit name ok detail; };
in
[
  (check "checks/system-manager-channels-json-byte-identical"
    (
      nixosCfg.environment.etc."nixpush/channels.json".text
      == smCfg.environment.etc."nixpush/channels.json".text
    )
    "expected the system-manager channels.json render to byte-equal the NixOS render for the identical config"
  )

  (check "checks/system-manager-flush-service-identical"
    (
      smCfg.systemd.services ? nixpush-flush
      &&
        smCfg.systemd.services.nixpush-flush.description
        == nixosCfg.systemd.services.nixpush-flush.description
      &&
        smCfg.systemd.services.nixpush-flush.serviceConfig.Type
        == nixosCfg.systemd.services.nixpush-flush.serviceConfig.Type
      &&
        smCfg.systemd.services.nixpush-flush.serviceConfig.ExecStart
        == nixosCfg.systemd.services.nixpush-flush.serviceConfig.ExecStart
      &&
        smCfg.systemd.services.nixpush-flush.unitConfig.StartLimitIntervalSec
        == nixosCfg.systemd.services.nixpush-flush.unitConfig.StartLimitIntervalSec
    )
    "expected the system-manager nixpush-flush service to match the NixOS definition (description, Type, ExecStart, StartLimitIntervalSec)"
  )

  (check "checks/system-manager-flush-timer-identical" (
    smCfg.systemd.timers ? nixpush-flush
    &&
      smCfg.systemd.timers.nixpush-flush.timerConfig == nixosCfg.systemd.timers.nixpush-flush.timerConfig
    && smCfg.systemd.timers.nixpush-flush.wantedBy == nixosCfg.systemd.timers.nixpush-flush.wantedBy
  ) "expected the system-manager nixpush-flush timer to match the NixOS timerConfig and wantedBy")

  (check "checks/system-manager-flush-path-identical"
    (
      smCfg.systemd.paths ? nixpush-flush
      && smCfg.systemd.paths.nixpush-flush.pathConfig == nixosCfg.systemd.paths.nixpush-flush.pathConfig
      && smCfg.systemd.paths.nixpush-flush.wantedBy == nixosCfg.systemd.paths.nixpush-flush.wantedBy
      &&
        smCfg.systemd.paths.nixpush-flush.unitConfig.StartLimitIntervalSec
        == nixosCfg.systemd.paths.nixpush-flush.unitConfig.StartLimitIntervalSec
    )
    "expected the system-manager nixpush-flush path unit to match the NixOS pathConfig, wantedBy and StartLimitIntervalSec"
  )

  (check "checks/system-manager-tmpfiles-durable-present" (
    builtins.any (lib.hasInfix "${smCfg.nixpush.spoolDir}/b") smCfg.systemd.tmpfiles.rules
    && builtins.any (lib.hasInfix "${nixosCfg.nixpush.spoolDir}/b") nixosCfg.systemd.tmpfiles.rules
  ) "expected a tmpfiles rule for the durable channel spool directory under both modules")

  (check "checks/system-manager-packages-contain-cli-and-provider"
    (
      lib.elem "nixpush" (pkgNames smCfg)
      && lib.elem "nixpush-provider-ntfy" (pkgNames smCfg)
      && lib.elem (drvPath smCfg.nixpush.package) (map drvPath smCfg.environment.systemPackages)
      && lib.elem (drvPath smCfg.nixpush.ntfy.package) (map drvPath smCfg.environment.systemPackages)
    )
    "expected system-manager systemPackages to contain both the nixpush CLI and the ntfy provider package"
  )

  (check "checks/system-manager-core-only-installs-cli-only" (
    lib.elem "nixpush" (pkgNames smCoreCfg)
    && !(lib.elem "nixpush-provider-ntfy" (pkgNames smCoreCfg))
    && !(smCoreCfg.nixpush.providers ? ntfy)
  ) "expected the core-only system-manager module to install just the CLI with no provider package")

  (check "checks/system-manager-core-only-no-durable-no-flush-units" (
    !(smCoreCfg.systemd.services ? nixpush-flush)
    && !(smCoreCfg.systemd.timers ? nixpush-flush)
    && !(smCoreCfg.systemd.paths ? nixpush-flush)
  ) "expected no flush service, timer or path unit when no channel sets durable = true")

  (check "checks/system-manager-core-only-unregistered-provider-fails"
    (
      let
        bad = {
          nixpush.enable = true;
          nixpush.channels.a = {
            provider = "ntfy";
            settings.topic = "example-a";
          };
        };
        badCfg = evalHost [
          nixpushSystemManagerCoreModule
          bad
        ];
        forced = builtins.tryEval badCfg.system.build.toplevel.drvPath;
      in
      !forced.success
    )
    "expected the core-only system-manager module to fail the build assertion when a channel names the unregistered ntfy provider"
  )
]
