# backplane-vm

Runs [Backplane](https://github.com/BackplaneWorks/Backplane) inside an
ephemeral NixOS microVM built with `agent-sandbox-kit`
(`mkAgentMicroVM`): the hub, every agent it starts, the desktop client and
KiCad. The client's windows appear on the host's Wayland desktop through
waypipe over the VM's ssh connection.

Backplane runs agents with full access by default (`bypassPermissions`,
`--dangerously-bypass-approvals-and-sandbox`), and its docs say pairing "does
not provide OS isolation". Here the VM is that isolation.

## Use

```sh
cd ~/hardware                    # the workspace: your projects, plus the hub's state
nix run /path/to/backplane-vm    # or: nix develop /path/to/backplane-vm, then backplane-vm
```

1. The VM boots and the hub starts.
2. If the launcher runs in a Wayland session, the desktop client starts in the VM once ssh is up and opens as a window on the host. It connects with the hub's token, so it needs no pairing.
3. The launcher also prints a one-time pairing link for the web UI in the host's browser, valid for 10 minutes. The web UI covers threads and chat, but has no CAD viewers.
4. A shell in the VM opens. Exiting it shuts the VM down.

In the client, add projects from the workspace. They have the same absolute
path inside the VM.

| | |
|---|---|
| `backplane-vm` | boot a VM for `$PWD` (or `$AGENT_VM_WORKSPACE`) |
| `backplane-vm list` | show running VMs |
| `backplane-vm attach [run.X]` | another shell in a running VM |
| `backplane-vm console [run.X]` | root shell on the VM's debug console, also while ssh is not up (leave with Ctrl-]) |
| `backplane-vm gui` | open the desktop client again |
| `backplane-vm gui kicad` | another GUI program from the VM (e.g. `kicad`, `pcbnew`) |
| `backplane-vm mount [--rw] [--path P] [DIR]` | read-only unless `--rw`; Ctrl-C unmounts. **VM running:** its file system via sshfs as `agent` (`P`, default `/`; hub state under `var/lib/backplane`; default DIR `$XDG_RUNTIME_DIR/backplane-vm-vm`). **No VM:** the hub image via fuse2fs, under the VM's lock (default DIR `$XDG_RUNTIME_DIR/backplane-vm-hub`) |
| `BACKPLANE_VM_PORT=N` | host port for the web UI (default 3800, else a free one) |
| `BACKPLANE_VM_GUI=0` | don't open the desktop client on start |
| `BACKPLANE_VM_WAYPIPE_ARGS="…"` | extra options for the client's `waypipe` (e.g. `--compress none`, `--video=sw`), for tuning a stuttering display |
| `BACKPLANE_VM_GUI_SIZE=WxH` | window size of the desktop client in logical px (default 1400x900); fewer pixels to draw on the CPU, e.g. `1600x1000` |
| `BACKPLANE_VM_GPU=1` | host GPU for the guest (experimental, see "Host GPU"); `0` turns it off (the default unless `gpuDefault = true`) |
| `BACKPLANE_VM_WAYPIPE_DMABUF=1` | waypipe without `--no-gpu` (GPU buffers/dmabuf), so Xwayland in the VM can offer DRI3 to the Venus driver; experimental |
| `BACKPLANE_VM_GPU_NODE=/dev/dri/renderD128` | which host GPU the VM uses (default: the first render node) |
| `BACKPLANE_VM_VULKAN=lvp` | in the VM, force the CPU Vulkan driver even when a GPU is there |
| `BACKPLANE_VM_AUDIO=0` | no sound card (and so no microphone) in the VM for this run |
| `<workspace>/.backplane-vm/gui.log` | log of the client started with the VM (host) |
| `journalctl -u backplane-hub` | hub log (in the VM) |

Claude uses the host's `~/.claude`, which the kit shares in. Log in on the
host, or once inside the VM with `claude`.

## How the GUI works

1. `backplane-vm gui` (and the launcher, once ssh is up) runs `waypipe ssh` into the VM. waypipe starts `waypipe server` in the VM and forwards its Wayland socket to your compositor through the ssh connection.
2. In the VM, `with-x11` starts `xwayland-satellite` on a free X display. GPUI's client is X11-only; xwayland-satellite turns its X windows into ordinary Wayland windows, so any compositor shows them.
3. The client draws with Vulkan on the CPU (Mesa lavapipe): the VM has no GPU. Backplane tests the client on lavapipe too, but the 3D view is slower.

The first attempt used qemu's `virtio-gpu-rutabaga` with cross-domain, the qemu
counterpart of microvm.nix's crosvm graphics. rutabaga_gfx 0.1.6's FFI aborted
qemu (null pointer passed to `slice::from_raw_parts`) as soon as the guest's
Wayland proxy connected. waypipe needs no device in qemu.

**Security cost.** Through waypipe, programs in the VM are Wayland clients of
your compositor. They can open windows, which could mimic host dialogs, and they
get the clipboard when one of their windows is focused. waypipe on the host
parses what the VM sends. Without the GUI (`BACKPLANE_VM_GUI=0`, or
`graphics = false`), none of that applies.

## Host GPU

**Experimental and untested.** `BACKPLANE_VM_GPU=1 nix run …` adds qemu's
`virtio-gpu-gl` with Venus (`-display egl-headless`, no host window) when the
host has `/dev/dri/renderD*`. The guest's Vulkan calls then run on the host's
GPU instead of lavapipe, and `with-x11` picks Mesa's Venus driver as soon as
the VM has a render node (it prints which one on start). Frames still travel
through waypipe. Needs a qemu with virglrenderer (nixpkgs' `qemu_kvm` has it)
and, on a non-NixOS host, a way for qemu to find the GPU drivers (nixGL).
Switch it off for good with `gpu = false;` in `flake.nix`, make it the
default with `gpuDefault = true;`, and size the host memory window with
`gpuHostMem` (default `2G`).

**Security cost.** The guest, agents included, can send Vulkan calls to the
host's graphics driver and virglrenderer. That is more attack surface than
the CPU renderer, which gives the guest nothing of the host's.

## Dictation

`backplane-voice` (`pkgs/backplane/voice.nix`) is built from source, and the
hub finds it through `BACKPLANE_VOICE_BIN`.

1. **Microphone.** The VM gets a `virtio-sound-pci` card. qemu connects it to
   the host's PipeWire: the card's input is your default microphone, and its
   output is the default sink.
2. **Recording in the VM.** The guest has plain ALSA, no PipeWire. The hub
   (user `agent`, group `audio`) records with `arecord` on `default`, a
   `plug` that converts to 16 kHz mono.
3. **Local model.** Go to Settings → Voice → download the local model. The
   helper fetches the sherpa-onnx runtime, Silero VAD, Parakeet TDT 0.6B (v2
   English, or v3 with 25 languages) and the end-of-turn model, ~0.5 GB in
   all. They go into `hub.img`, each file checked against the pins in the
   helper. The runtime's libraries are prebuilt. They need only `libstdc++`
   beyond the process, which the wrapper puts on `LD_LIBRARY_PATH`. While
   loaded, the model takes ~0.7 GB of the VM's RAM.

**Security cost.** While the VM runs, everything in it, agents included,
can record your default microphone whenever it likes. You can see it on the
host: the recording shows up as the PipeWire stream `backplane-vm-mic`, for
example in pavucontrol, and in the desktop's microphone indicator.
`BACKPLANE_VM_AUDIO=0` (per run) or `voice = false` (in `flake.nix`) removes
the card. If the host has no PipeWire socket, the VM boots without one.

## What is isolated, and what is not

From the kit:

- qemu/KVM, started without root on the host.
- The agent user has no sudo, no `wheel`, and is not a trusted nix user.
- The VM has its own nix-daemon, and the root filesystem and store overlay are thrown away on exit.
- nftables blocks the host (`10.0.2.2`) and private/LAN ranges.

This repo adds:

- **Hub as a service.** `backplane-hub` runs as the agent user, with `--no-tailscale`, `BACKPLANE_NO_UPDATE=1` and `BACKPLANE_NO_SCOPE=1`. It is built from source in `pkgs/backplane/`.
- **Hub state persists.** It lives in `<workspace>/.backplane-vm/hub.img`, an ext4 image of 20 GiB that is created sparse. A tmpfs mounted over that directory in the guest keeps it out of agents' reach. A lock lets only one VM per workspace run at a time.
- **Two port forwards** to the host's loopback: ssh and the hub, the hub defaulting to `127.0.0.1:3800`.

What the VM can still reach or do:

- **Writable from inside:** the workspace and `~/.claude`.
- **Network:** the VM can reach the whole internet. The kit's domain allowlist covers only its sandboxed `claude`/`bash`, not the hub's agents. Limiting this is the next step: send all of the guest's egress through an allowlist proxy.
- **Secrets:** the vault, paired devices and the hub token live in `hub.img`. Agents run as the same user as the hub, so they can read them, just as they could on the host.

## What works and what doesn't

- **Expected to work:** board, schematic, 3D and mech viewers in the desktop client, `kicad-cli` exports, ERC/DRC, git, threads, bots, and the web UI.
- **KiCad is [Backplane's fork](https://github.com/BackplaneWorks/Backplane_KiCad)**, which agents edit boards and schematics through (IPC). It comes from the official self-contained Linux bundle (`pkgs/backplane-kicad/bin.nix`, x86_64 only, ~1 GB download, ~4 GB unpacked). The bundle starts its programs through its own loader and libraries, so Nix leaves it untouched. `pkgs/backplane-kicad/release.nix` also pins the fork's source tarball, for a later build from source. Stock KiCad instead: `kicad = pkgs: pkgs.kicad-small;`. KiCad's GUI from the VM: `backplane-vm gui kicad`.
- **Not built:** the Browser tab, because the client is built without CEF.
- **FreeCAD** comes from nixpkgs, and **SolidCraft** from its release tarball at the version Backplane pins (`pkgs/solidcraft.nix`). The hub finds them through `BACKPLANE_FREECAD` and `BACKPLANE_SOLIDCRAFT`. Switch them off with `freecad = _: null;` or `solidcraft = false;`.
- **Other agents (Codex, Grok, …):** add them with `extraPackages` in `flake.nix`.

## Layout

- `flake.nix`: inputs and per-system outputs. This is where git identity and extra packages are set. The Backplane source is the flake input `backplane-src`, pinned to a release tag.
- `vm.nix`: the guest module (hub service, volume, port forward, pairing, GUI) and the host-side launcher.
- `pkgs/backplane/`: everything built from source, with [crane](https://github.com/ipetkov/crane).
  - `default.nix`: the hub plus `backplane-step2glb` (CMake against nixpkgs' OpenCascade).
  - `gpui.nix`: the desktop client, without CEF, with thin LTO instead of upstream's fat LTO.
  - `voice.nix`: the dictation helper. The local engine's runtime and models are downloaded at run time, not by Nix.
- `pkgs/solidcraft.nix`: SolidCraft from the official release (not built from source: ~1.3 GB of Rust).
- `pkgs/backplane-kicad/`: Backplane's KiCad fork. `release.nix` (version, bundle and source hashes), `bin.nix` (the bundle; a `source.nix` can sit beside it later).
  - A source build carries no telemetry key and no Google OAuth client.

## Builds and caching

crane builds each Rust program in two derivations:

1. **Dependencies:** the crates.io dependencies alone (`.#backplane-deps`, `.#backplane-gpui-deps`, `.#backplane-voice-deps`). They change only with the lockfile.
2. **The program:** built on top of those artifacts. Changes to build steps rebuild only this part.

Nothing of either comes from cache.nixos.org; the Rust toolchain and system libraries do. To keep the dependency builds through garbage collection:

```sh
nix build .#backplane-deps .#backplane-gpui-deps .#backplane-voice-deps -o .gcroots/deps
```

To share builds between machines, you'd need your own binary cache (cachix, attic, `nix copy`).

Bumping Backplane: change the tag of `backplane-src` and `backplaneVersion` in
`flake.nix`, then run `nix flake update backplane-src`.

## Coupling to agent-sandbox-kit

`vm.nix` replaces the kit's `microvm.extraArgsScript` to add the hub's port
forward, the debug console and the sound card, and reuses the kit's netdev id, MAC and `romfile=`
setting, its `agent-ctl` service and `/mnt/agent-ctl` files, and its
`workspace` symlink in the run directory (the hub image path goes through it).
Changes to those in `agent-microvm.nix` need the same change here.
