# Backplane KiCad (github.com/BackplaneWorks/Backplane_KiCad): KiCad with the
# board/schematic IPC APIs Backplane's agents edit through. One release, shared
# by the variants built from it:
#   ./bin.nix     the official self-contained Linux bundle (in use)
#   ./source.nix  (not yet) nixpkgs' KiCad built from `sourceAsset`
#
# Keep in step with the Backplane version: the hub pins this release in
# native/host/src/kicad/install.rs (`LINUX`). Hashes from the release's SHA256SUMS.
rec {
  version = "10.99.0-bp.13.5";
  tag = "backplane-kicad-v${version}";
  baseUrl = "https://github.com/BackplaneWorks/Backplane_KiCad/releases/download/${tag}";

  # Prebuilt bundle: its own glibc, GTK, wxWidgets, OCCT, ... and wrappers
  # that start every program through the bundled loader. x86_64 only.
  binAsset = {
    name = "backplane-kicad-linux-x86_64-${version}.tar.gz";
    sha256 = "cc8b7ad1a09ab684b612d35fbfbc2ffcad3b9a0909b7f0f65b676a46aa05a5b6";
  };

  # The fork's source at this release, for building it ourselves later
  sourceAsset = {
    name = "backplane-kicad-linux-x86_64-${version}-source.tar.gz";
    sha256 = "a051e5c171e73035aa0b6570e0f176d669d259f06f90b4deb74116efd467e920";
  };
}
