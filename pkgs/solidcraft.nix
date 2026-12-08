# SolidCraft (github.com/tangency-labs/solidcraft, Apache-2.0): the parametric
# CAD that Backplane embeds for mechanical parts. `solidcraft` is the window
# program, `solidcraft-cli` the agents' MCP server, renders and measurements.
#
# From the official release tarball, at exactly the version and sha256 that
# Backplane's hub pins for its own one-click install
# (native/host/src/solidcraft/runtime.rs: VERSION, LINUX_X64, LINUX_ARM64),
# so the hub sees the SolidCraft it expects. Bump together with Backplane.
#
# Not built from source: the repo is ~1.3 GB of Rust, far heavier to build
# than Backplane itself.
#
# Both programs link only glibc/libgcc; graphics, input and D-Bus are
# dlopen()ed, so those go on the RUNPATH explicitly.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  vulkan-loader,
  libglvnd,
  wayland,
  libxkbcommon,
  libxcb,
  libx11,
  libxcursor,
  libxi,
  libxrandr,
  dbus,
  fontconfig,
  freetype,
}:
let
  version = "0.50.0";

  sources = {
    x86_64-linux = {
      arch = "x86_64";
      sha256 = "b0c63f45fe58ab13c40145132b21fdc309f45e294301f1ba525050aa99575920";
    };
    aarch64-linux = {
      arch = "aarch64";
      sha256 = "5a5c6e87533f70de2ad0fcc23c7b36f45144ccf9ded77ff0099cbbea39b4c337";
    };
  };
  source =
    sources.${stdenv.hostPlatform.system}
      or (throw "solidcraft: no release for ${stdenv.hostPlatform.system}");

  runtimeLibs = [
    vulkan-loader
    libglvnd
    wayland
    libxkbcommon
    libxcb
    libx11
    libxcursor
    libxi
    libxrandr
    dbus
    fontconfig
    freetype
  ];
in
stdenv.mkDerivation {
  pname = "solidcraft";
  inherit version;

  src = fetchurl {
    url = "https://github.com/tangency-labs/solidcraft/releases/download/v${version}/solidcraft-${version}-linux-${source.arch}.tar.gz";
    inherit (source) sha256;
  };

  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];

  dontBuild = true;
  # Large Rust binaries with embedded assets; keep them as released
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out
    cp -r bin share $out/
    runHook postInstall
  '';

  postFixup = ''
    for p in $out/bin/solidcraft $out/bin/solidcraft-cli; do
      patchelf --add-rpath ${lib.makeLibraryPath runtimeLibs} "$p"
    done
  '';

  meta = {
    description = "Parametric 3D CAD in Rust (prebuilt release, the version Backplane pins)";
    homepage = "https://github.com/tangency-labs/solidcraft";
    license = lib.licenses.asl20;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = builtins.attrNames sources;
    mainProgram = "solidcraft";
  };
}
