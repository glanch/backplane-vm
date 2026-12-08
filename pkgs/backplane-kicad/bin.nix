# Backplane KiCad from the official self-contained Linux bundle (variant B;
# see ./release.nix). The bundle carries its own glibc and every library, and
# its bin/ wrappers run each program as
#   <root>/lib/ld-linux-x86-64.so.2 --library-path <root>/lib <root>/bin/<prog>.real
# so it needs no patching on NixOS. The fixup phase is off entirely: strip,
# patchelf and shebang patching would only alter the bundled files.
#
# Layout: the bundle as released in <out>/lib/backplane-kicad, plus wrappers
# in <out>/bin. The bundle's own wrappers find their root via `dirname $0`,
# which breaks when called through a profile symlink (/run/current-system/sw/
# bin/...); ours always exec them by their absolute store path. Ours also put
# the tools those wrappers use (dirname, mkdir, grep, mktemp, ...) on PATH.
#
# Unpacked size is ~4 GB, mostly share/kicad (symbols, footprints, 3D models).
{
  lib,
  stdenvNoCC,
  fetchurl,
  runtimeShell,
  coreutils,
  gnugrep,
}:
let
  release = import ./release.nix;
in
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "backplane-kicad";
  inherit (release) version;

  src = fetchurl {
    url = "${release.baseUrl}/${release.binAsset.name}";
    inherit (release.binAsset) sha256;
  };

  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/lib $out/bin
    bundle=$out/lib/backplane-kicad
    cp -a . "$bundle"

    # One wrapper per program the bundle starts (those with a .real)
    for real in "$bundle"/bin/*.real; do
      prog=$(basename "$real" .real)
      cat >"$out/bin/$prog" <<EOF
    #!${runtimeShell}
    export PATH=${lib.makeBinPath [ coreutils gnugrep ]}\''${PATH:+:\$PATH}
    exec "$bundle/bin/$prog" "\$@"
    EOF
      chmod +x "$out/bin/$prog"
    done

    runHook postInstall
  '';

  passthru = {
    inherit release;
    # For the hub: the bundle's own kicad-cli, called by its absolute path.
    # The hub reads <bin>/../manifest.json to tell the fork from stock KiCad
    # (version "...-bp.N"), so it must not get the wrapper in $out/bin.
    kicadCli = "${finalAttrs.finalPackage}/lib/backplane-kicad/bin/kicad-cli";
  };

  meta = {
    description = "Backplane's KiCad fork with agent IPC APIs (official self-contained bundle)";
    homepage = "https://github.com/BackplaneWorks/Backplane_KiCad";
    license = lib.licenses.gpl3Plus;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
    mainProgram = "kicad";
  };
})
