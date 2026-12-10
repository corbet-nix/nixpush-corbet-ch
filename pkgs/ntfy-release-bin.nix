# SPDX-License-Identifier: MIT OR Apache-2.0
# pkgs/ntfy-release-bin.nix
#
# The official ntfy release binary (server and client in one), linux amd64, from the tarball of
# github.com/binwiederhier/ntfy. The release is a static executable (Go, no libc), which is what a
# shared host without Nix and with its own libc needs: copy `bin/ntfy` as it is. Bump: change
# `version` and `hash` together (`nix hash file --type sha256 --sri <tarball>`).
{
  stdenvNoCC,
  fetchurl,
  file,
}:
stdenvNoCC.mkDerivation rec {
  pname = "ntfy-release-bin";
  version = "2.38.3";
  src = fetchurl {
    url = "https://github.com/binwiederhier/ntfy/releases/download/v${version}/ntfy_${version}_linux_amd64.tar.gz";
    hash = "sha256-tHu/t/k/CZOqGfwEEqaG8R6jUGRPzqWYuMN7yuPO2eg=";
  };
  nativeBuildInputs = [ file ];
  dontConfigure = true;
  dontBuild = true;
  dontFixup = true; # no patchelf, no strip: the file stays byte-identical to the release
  installPhase = ''
    runHook preInstall
    install -Dm755 ntfy $out/bin/ntfy
    runHook postInstall
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    file $out/bin/ntfy | tee /dev/stderr | grep -q "statically linked"
  '';
  meta = {
    description = "The official ntfy release binary (server and client), statically linked";
    homepage = "https://ntfy.sh";
    platforms = [ "x86_64-linux" ];
  };
}
