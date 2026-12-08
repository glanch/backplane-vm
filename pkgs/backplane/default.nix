# Backplane's hub built from source with crane, laid out like a release's
# headless part: <out>/lib/backplane/{backplane-hub, backplane-step2glb,
# assets, kistack, COMMIT}. The hub finds its helpers beside its resolved
# executable.
#
# crane splits the build: `cargoArtifacts` (buildDepsOnly) compiles only the
# crates.io dependencies and depends on nothing but Cargo.lock/Cargo.toml, so
# changes to this file's build steps rebuild the hub crate alone.
#
# The desktop client is ./gpui.nix. Left out entirely: backplane-voice
# (dictation, sherpa-onnx) and backplane-browser (Bun + Chromium, the
# desktop Browser tab).
#
# Unlike a release, this build has no telemetry key/URL and no Google OAuth
# client compiled in (`option_env!` at build time).
{
  lib,
  stdenv,
  craneLib,
  # The Backplane source tree (flake input) and its version/commit
  backplaneSrc,
  version,
  rev,
  # Max parallel rustc jobs for the hub crate itself (RAM: ~4 GiB each)
  buildJobs ? 4,
  cmake,
  ninja,
  opencascade-occt,
  python3,
}:
let
  src = backplaneSrc;

  # STEP -> GLB mesher. A release links a pinned static OCCT 7.9.2;
  # nixpkgs' shared OCCT 7.9.x works too (XSAlgo_ShapeProcessor needs >= 7.9).
  step2glb = stdenv.mkDerivation {
    pname = "backplane-step2glb";
    inherit version;
    src = "${src}/native/step2glb";
    nativeBuildInputs = [
      cmake
      ninja
    ];
    buildInputs = [ opencascade-occt ];
    # install(... DESTINATION .) puts the program at the prefix root
    postInstall = ''
      mkdir -p $out/bin
      mv $out/backplane-step2glb $out/bin/
    '';
    meta.mainProgram = "backplane-step2glb";
  };

  # Shared by the deps-only and the final build: anything that changes how
  # cargo compiles (flags, profile, env) must be identical in both, or the
  # final build recompiles the dependencies.
  commonArgs = {
    pname = "backplane-hub";
    inherit version src;
    strictDeps = true;

    # The workspace is native/host, but the crate embeds files from all over
    # the tree (web/dist, assets, i18n, deploy/skills, ...): keep the whole
    # source and only move into the subdirectory (crane FAQ:
    # "workspace not at source root")
    cargoLock = "${src}/native/host/Cargo.lock";
    cargoToml = "${src}/native/host/Cargo.toml";
    postUnpack = ''
      cd $sourceRoot/native/host
      sourceRoot="."
    '';

    # Upstream's cargo config links with clang + mold (`-fuse-ld=mold`),
    # which the Nix build env doesn't have; use nixpkgs' default linker
    postPatch = ''
      rm -f .cargo/config.toml
    '';

    cargoExtraArgs = "--locked --bin backplane-hub";

    # The tests want stand-in agents, fixtures on writable paths and loopback
    # servers; upstream runs them on its own machines
    doCheck = false;
  };

  cargoArtifacts = craneLib.buildDepsOnly (
    commonArgs
    // {
      # Only `cargo build`: the default also runs `cargo check` first, which
      # compiles everything a second time for artifacts we never use
      cargoCheckCommand = "true";
    }
  );
in
craneLib.buildPackage (
  commonArgs
  // {
    pname = "backplane";
    inherit cargoArtifacts;

    # Memory: the hub is one crate of ~210k lines, and upstream's 4 codegen
    # units make each LLVM module huge (several GB apiece). 16 smaller units
    # with at most 4 compiled at once keep the final build within ~16 GiB
    # machines. A package-specific profile and the job count leave the
    # dependencies' fingerprints alone, so cargoArtifacts stay valid.
    cargoExtraArgs = "${commonArgs.cargoExtraArgs} --config profile.release.package.backplane-hub.codegen-units=16";

    nativeBuildInputs = [ python3 ];

    env = {
      CARGO_BUILD_JOBS = toString buildJobs;
      # Compiled in (`/hello`, the guard's identity check); a release uses
      # `git rev-parse --short HEAD`
      BACKPLANE_COMMIT = builtins.substring 0 10 rev;
    };

    postInstall = ''
      dest=$out/lib/backplane
      mkdir -p "$dest"
      mv $out/bin/backplane-hub "$dest/"
      ln -s "$dest/backplane-hub" $out/bin/backplane-hub
      ln -s ${lib.getExe step2glb} "$dest/backplane-step2glb"

      # As release.yml lays them out beside the hub
      cp -r ${src}/assets "$dest/assets"
      python3 ${src}/scripts/kistack.py build "$dest/kistack"
      echo ${rev} > "$dest/COMMIT"
      # Copied from the store read-only
      chmod -R u+w "$dest"
    '';

    # Keep KiStack's scripts byte for byte as pinned (#!/usr/bin/env works
    # in the NixOS guest anyway)
    dontPatchShebangs = true;

    passthru = {
      inherit step2glb cargoArtifacts;
    };

    meta = {
      description = "Backplane hub (headless), built from source";
      homepage = "https://github.com/BackplaneWorks/Backplane";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = "backplane-hub";
    };
  }
)
