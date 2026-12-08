# Backplane's speech-to-text helper (backplane-voice, native/voice) from
# source with crane. The hub starts it as a child for dictation: it records
# the microphone (pw-record, parecord or arecord) and decodes either with
# OpenAI or locally with sherpa-onnx (Parakeet TDT 0.6B v2/v3 + Silero VAD).
#
# The local engine's runtime and models are not part of this package: the
# helper downloads them (Settings > Voice) into <hub home>/voice/local, each
# checked against pins compiled into it (npm sha512, per-file sha256):
#   runtime-2.0.1-linux-x64/  libsherpa-onnx-c-api.so, libonnxruntime.so
#   sherpa-onnx-nemo-parakeet-tdt-0.6b-*-int8/
# It dlopen()s those prebuilt libraries. They have no RUNPATH and need
# libstdc++, which NixOS has in no default search path, so the wrapper puts
# it on LD_LIBRARY_PATH (glibc, libm, libgcc_s are already in the process).
#
# Layout: <out>/lib/backplane-voice/{backplane-voice, silero_vad.onnx}: the
# helper takes the VAD from beside its executable instead of downloading it
# (local.rs `vad_bundled`), as in upstream's release archives. <out>/bin has
# the wrapper; the hub gets it through BACKPLANE_VOICE_BIN.
{
  lib,
  stdenv,
  craneLib,
  backplaneSrc,
  version,
  rev,
  makeWrapper,
  alsa-utils,
  ffmpeg-headless,
}:
let
  src = backplaneSrc;

  commonArgs = {
    pname = "backplane-voice";
    inherit version src;
    strictDeps = true;

    cargoLock = "${src}/native/voice/Cargo.lock";
    cargoToml = "${src}/native/voice/Cargo.toml";
    postUnpack = ''
      cd $sourceRoot/native/voice
      sourceRoot="."
    '';

    # clang + mold in upstream's cargo config (see ./default.nix)
    postPatch = ''
      rm -f .cargo/config.toml
    '';

    cargoExtraArgs = "--locked --bin backplane-voice";

    # Its tests run mock servers and a C compiler over sherpa/c-api.h
    doCheck = false;
  };

  cargoArtifacts = craneLib.buildDepsOnly (commonArgs // { cargoCheckCommand = "true"; });
in
craneLib.buildPackage (
  commonArgs
  // {
    inherit cargoArtifacts;

    env.BACKPLANE_COMMIT = builtins.substring 0 10 rev;

    # The VAD beside the helper is read-only in the store, and fs::copy keeps
    # that mode; the install then opens the copy for writing to fsync it
    # (sync_file) and fails with EACCES. Make the copy writable. Only in the
    # final build, so the dependency artifacts stay valid.
    postPatch = commonArgs.postPatch + ''
      substituteInPlace src/local.rs --replace-fail \
        '    fs::copy(b, p).is_ok()
      }' \
        '    fs::copy(b, p).is_ok() && { use std::os::unix::fs::PermissionsExt; fs::set_permissions(p, fs::Permissions::from_mode(0o644)).is_ok() }
      }'
    '';

    nativeBuildInputs = [ makeWrapper ];

    postInstall = ''
      dest=$out/lib/backplane-voice
      mkdir -p "$dest" $out/share/licenses/backplane-voice
      mv $out/bin/backplane-voice "$dest/"
      cp vad/silero_vad.onnx "$dest/"
      cp vad/silero_vad.LICENSE vad/README.md $out/share/licenses/backplane-voice/
      cp -r ${src}/deploy/licenses/voice-engine $out/share/licenses/backplane-voice/
      # read-only from the store; crane's fixup edits files in $out
      chmod -R u+w $out/share/licenses $dest

      # arecord: the recorder in the VM (plain ALSA, no PipeWire there);
      # ffmpeg: `file` (recordings, ring notes) with the local engine
      makeWrapper "$dest/backplane-voice" $out/bin/backplane-voice \
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath [ stdenv.cc.cc.lib ]} \
        --suffix PATH : ${
          lib.makeBinPath [
            alsa-utils
            ffmpeg-headless
          ]
        }
    '';

    passthru = {
      inherit cargoArtifacts;
    };

    meta = {
      description = "Backplane's dictation helper (OpenAI or local sherpa-onnx), built from source";
      homepage = "https://github.com/BackplaneWorks/Backplane";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = "backplane-voice";
    };
  }
)
