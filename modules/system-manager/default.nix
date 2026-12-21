# SPDX-License-Identifier: MIT OR Apache-2.0
# modules/system-manager/default.nix
#
# nixpush system-manager wiring: the system-manager analogue of
# `nixosModules.default` -- the portable core plus the system-manager
# host wiring (modules/system-manager/core.nix) and the unchanged
# first-party ntfy provider (modules/providers/ntfy.nix).
{
  imports = [
    ./core.nix
    ../providers/ntfy.nix
  ];
}
