# Backplane's desktop client (backplane-gpui) from source with crane, without
# the `cef` feature: no embedded Chromium, so no Browser tab; everything else
# (viewers, threads, terminals) is the client's own GPUI drawing.
#
# On Linux it is an X11 program (gpui's `x11` feature) that renders with
# Vulkan, loaded at run time. In the VM it runs on Xwayland behind
# wayland-proxy-virtwl, with Mesa's lavapipe (or gfxstream) as the driver.
#
# crane: `cargoArtifacts` holds the ~750 compiled dependencies and only
# changes with Cargo.lock/Cargo.toml (or the flags in commonArgs), so changes
# to the build steps below rebuild the client crate (and its vendored gpui)
# alone.
#
# Profile: upstream's release profile is fat LTO with one codegen unit,
# which makes every final link take many minutes. Here: thin LTO and 16
# codegen units, a bit larger and marginally slower, much faster to build.
#
# Layout: <out>/lib/backplane-gpui/{backplane-gpui, assets}: the client
# looks for assets/ beside its resolved executable (src/art.rs).
{
  lib,
  craneLib,
  backplaneSrc,
  version,
  rev,
  # Max parallel rustc jobs for the client crate itself (RAM: ~4 GiB each)
  buildJobs ? 4,
  pkg-config,
  freetype,
  fontconfig,
  libxcb,
  libxkbcommon,
  libx11,
  libxcursor,
  libxi,
  vulkan-loader,
  wayland,
  zlib,
}:
let
  src = backplaneSrc;

  # Loaded at run time (dlopen) or linked: kept on the binary's RUNPATH
  runtimeLibs = [
    freetype
    fontconfig
    libxcb
    libxkbcommon
    libx11
    libxcursor
    libxi
    vulkan-loader
    wayland
  ];

  # Identical for the deps-only and the final build (see ./default.nix)
  commonArgs = {
    pname = "backplane-gpui";
    inherit version src;
    strictDeps = true;

    # build.rs reads ../../assets/web/style.css and ../winres.rs: keep the
    # whole tree, build in native/gpui
    cargoLock = "${src}/native/gpui/Cargo.lock";
    cargoToml = "${src}/native/gpui/Cargo.toml";
    postUnpack = ''
      cd $sourceRoot/native/gpui
      sourceRoot="."
    '';

    # Upstream's cargo config links with clang + mold (`-fuse-ld=mold`),
    # which the Nix build env doesn't have; use nixpkgs' default linker
    postPatch = ''
      rm -f .cargo/config.toml
    '';

    cargoExtraArgs = "--locked --bin backplane-gpui";

    env = {
      CARGO_PROFILE_RELEASE_LTO = "thin";
      CARGO_PROFILE_RELEASE_CODEGEN_UNITS = "16";
    };

    nativeBuildInputs = [ pkg-config ];
    buildInputs = [
      freetype
      fontconfig
      libxcb
      libxkbcommon
      zlib
    ];

    # Upstream tests the client on a private Xvfb with stand-in hubs
    doCheck = false;
  };

  cargoArtifacts = craneLib.buildDepsOnly (
    commonArgs
    // {
      # crane replaces every local crate with an empty one, but vendor/ holds
      # upstream's [patch.crates-io] overrides (xattr, gpui, zed-xim,
      # xim-ctext) that crates.io dependencies call into (zed-async-tar uses
      # xattr::set). Keep them real; that also caches the gpui crate.
      dummySrc = craneLib.mkDummySrc {
        inherit src;
        inherit (commonArgs) cargoLock;
        extraDummyScript = ''
          rm -rf $out/native/gpui/vendor
          cp -r ${src}/native/gpui/vendor $out/native/gpui/vendor
          chmod -R u+w $out/native/gpui/vendor
        '';
      };
      # Only `cargo build`: the default also runs `cargo check` first, which
      # compiles everything a second time for artifacts we never use
      cargoCheckCommand = "true";
    }
  );
in
craneLib.buildPackage (
  commonArgs
  // {
    inherit cargoArtifacts;

    env = commonArgs.env // {
      # At most `buildJobs` of the client's 16 codegen units at once (memory; see
      # ./default.nix). Not part of any fingerprint, so cargoArtifacts stay valid.
      CARGO_BUILD_JOBS = toString buildJobs;
      BACKPLANE_COMMIT = builtins.substring 0 10 rev;
    };

    postInstall = ''
      dest=$out/lib/backplane-gpui
      mkdir -p "$dest"
      mv $out/bin/backplane-gpui "$dest/"
      ln -s "$dest/backplane-gpui" $out/bin/backplane-gpui
      cp -r ${src}/assets "$dest/assets"
      chmod -R u+w "$dest/assets"
    '';

    # Vulkan, fontconfig and wayland are dlopen()ed, so the fixup's RUNPATH
    # shrinking would drop them; add them after it.
    postFixup = ''
      patchelf --add-rpath ${lib.makeLibraryPath runtimeLibs} $out/lib/backplane-gpui/backplane-gpui
    '';

    passthru = {
      inherit cargoArtifacts;
    };

    meta = {
      description = "Backplane desktop client (GPUI, without CEF), built from source";
      homepage = "https://github.com/BackplaneWorks/Backplane";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = "backplane-gpui";
    };
  }
)
