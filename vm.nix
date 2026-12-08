# Backplane's hub inside the agent microVM (agent-sandbox-kit's
# mkAgentMicroVM), with its web UI forwarded to the host's loopback.
#
#   host browser ── http://127.0.0.1:<port> ── slirp hostfwd ──┐
#   guest:  backplane-hub --host 0.0.0.0 --port 3800 (user agent)
#             ├─ claude (full access, but only inside the VM)
#             ├─ kicad-cli, git, python3, ...
#             └─ state: ext4 image <workspace>/.backplane-vm/hub.img
#
# Everything the kit sets up stays: no sudo/wheel, own nix-daemon, nftables
# that blocks the host (10.0.2.2) and private ranges, ephemeral root and
# store overlay. On top of that this adds:
#   - a persistent volume for the hub's home (threads, event log, vault,
#     paired devices), stored as an image in the workspace and hidden from
#     guest processes by a tmpfs mounted over it,
#   - the hub as a systemd service running as the agent user,
#   - a second port forward for the hub,
#   - `backplane-session`, which waits for the hub, creates a one-time
#     pairing link for the host's browser and then opens a shell,
#   - GUI (`graphics`): waypipe over the ssh connection (microvm.nix's other
#     graphics path, there over vsock), xwayland-satellite in the guest for
#     X11 programs, Mesa lavapipe for Vulkan. The desktop client
#     (`backplane-gui`), KiCad etc. run in the VM and show up as windows on
#     the host's Wayland desktop; qemu gets no GPU device at all.
#   - a root shell on a debug console (`backplane-vm console`).
#
# Called from ./flake.nix with the kit's lib for this system.
{
  # agent-sandbox-kit.lib.${system}
  kit,
  # crane (flake input) and the Backplane source tree (flake input,
  # flake = false) with its version and commit
  crane,
  backplaneSrc,
  backplaneVersion,
  backplaneRev,
  # Max parallel rustc jobs when building the hub and the desktop client
  # (not their dependencies, which are not limited). Each job can take
  # ~4 GiB; 4 fits a 16 GiB host, raise it on a bigger one.
  buildJobs ? 4,
  name ? "backplane-vm",
  # Must equal the host uid that launches the VM (9p permissions)
  uid ? 1000,
  vcpu ? 4,
  # MiB. Hub, agents, kicad-cli and the desktop client share it; the guest
  # root is tmpfs. Guest RAM is a shared memfd (because of the 9p shares):
  # whatever the guest touches stays allocated on the host and can only be
  # swapped, so leave the host room (16 GiB host: 6 GiB here is plenty).
  mem ? 6144,
  # MiB, sparse; the kit's writable nix store layer (thrown away per run)
  overlaySize ? 65536,
  # The kit's hostStore: load the host's whole nix DB into the guest at boot
  # (ordered before sshd) so host-built paths count as valid there. Costs
  # boot time and tmpfs RAM proportional to the host store's size; with a
  # large host store it held the guest's DB ("database is busy") and sshd
  # past the launcher's 180 s. Off: the hub doesn't need it, and nix in the
  # VM substitutes from the shared cache instead.
  hostStore ? false,
  # MiB, sparse; the hub's persistent home. Only used when the image is
  # first created; grow it by hand (truncate + resize2fs) later.
  hubSize ? 20480,
  # Host port tried first for the hub's web UI (BACKPLANE_VM_PORT overrides)
  defaultHostPort ? 3800,
  # pkgs -> KiCad package providing kicad-cli (and the GUI programs), or
  # null for none. Default: Backplane's KiCad fork (agents edit boards and
  # schematics through its IPC APIs), from its official bundle
  # (./pkgs/backplane-kicad/bin.nix; x86_64 only). Stock KiCad instead
  # (viewing and export only): (pkgs: pkgs.kicad-small)
  kicad ? (
    pkgs:
    if pkgs.stdenv.hostPlatform.isx86_64 then
      pkgs.callPackage ./pkgs/backplane-kicad/bin.nix { }
    else
      pkgs.kicad-small
  ),
  # pkgs -> FreeCAD (agents model enclosures/brackets with it; the hub also
  # meshes STEP with it when step2glb can't), or null for none
  freecad ? (pkgs: pkgs.freecad),
  # SolidCraft (./pkgs/solidcraft.nix, the version the hub pins): parametric
  # CAD for mechanical parts, the agents' solidcraft_* MCP tools
  solidcraft ? true,
  # pkgs -> extra programs on the hub's (and so the agents') PATH,
  # e.g. (pkgs: [ pkgs.codex pkgs.freecad ])
  extraPackages ? (pkgs: [ ]),
  # Environment for the hub and everything it starts (git identity, ...)
  env ? { },
  # Passed through to the kit: agent-sandbox setup for the sandboxed
  # claude/bash it also installs (not used by the hub itself)
  sandboxPackages ? [ ],
  sandboxDomains ? { },
  # GUI: guest windows (the desktop client, KiCad, ...) as windows on the
  # host's Wayland desktop through waypipe over ssh. The launcher starts the
  # client when it runs with $WAYLAND_DISPLAY set (BACKPLANE_VM_GUI=0: not);
  # `backplane-vm gui [command]` opens it (or another program) again.
  # (qemu's virtio-gpu-rutabaga cross-domain was tried first: rutabaga_gfx
  # 0.1.6's FFI aborted qemu as soon as the guest proxy connected.)
  graphics ? true,
  # Dictation (Settings > Voice): builds backplane-voice and gives the VM a
  # sound card (virtio-sound) whose input is the host's default microphone,
  # through qemu's PipeWire backend. The local engine (Parakeet via
  # sherpa-onnx, ~0.5 GB download, ~0.7 GB RAM while loaded) runs in the
  # VM. Per run: BACKPLANE_VM_AUDIO=0, or no PipeWire on the host: no card.
  voice ? true,
  # Host GPU for the guest (EXPERIMENTAL, untested): qemu's virtio-gpu-gl
  # with Venus, which forwards the guest's Vulkan calls to the host GPU, so
  # the client stops rendering on the CPU (lavapipe). Built in by default, but
  # only used per run with BACKPLANE_VM_GPU=1 (default: `gpuDefault`), and only
  # when the host has a render node (/dev/dri/renderD*). Needs a qemu with
  # virglrenderer (nixpkgs' qemu_kvm) and Mesa's Venus driver in the guest.
  # Security cost: the guest, agents included, can send Vulkan calls to the
  # host's graphics driver. Frames still travel through waypipe.
  gpu ? true,
  gpuDefault ? false,
  # Size of the virtio-gpu host memory window (venus needs more than 256M)
  gpuHostMem ? "2G",
  # Extra NixOS modules for the guest
  extraModules ? [ ],
}:
let
  # The guest's hub port; the host side is chosen per run
  hubPort = 3800;
  stateDir = "/var/lib/backplane";
  hubHome = "${stateDir}/hub";
  # Per workspace, beside the projects. Relative to the kit's run dir, in
  # which `workspace` is a symlink to the real workspace.
  stateDirName = ".backplane-vm";
  # The kit's read-only per-run share (workspace path, $HOME path, ...)
  ctlDir = "/mnt/agent-ctl";

  # Hub and desktop client for a given package set (guest and flake outputs)
  backplanePackages =
    pkgs:
    let
      args = {
        craneLib = crane.mkLib pkgs;
        inherit backplaneSrc;
        version = backplaneVersion;
        rev = backplaneRev;
      };
    in
    {
      backplane = pkgs.callPackage ./pkgs/backplane (args // { inherit buildJobs; });
      backplane-gpui = pkgs.callPackage ./pkgs/backplane/gpui.nix (args // { inherit buildJobs; });
      backplane-voice = pkgs.callPackage ./pkgs/backplane/voice.nix args;
    };

  backplaneModule =
    { lib, pkgs, ... }:
    let
      inherit (backplanePackages pkgs) backplane backplane-gpui backplane-voice;
      kicadPkg = kicad pkgs;
      freecadPkg = freecad pkgs;
      solidcraftPkg = if solidcraft then pkgs.callPackage ./pkgs/solidcraft.nix { } else null;

      # Runs a program under waypipe (WAYLAND_DISPLAY set by `waypipe server`)
      # with an X server for X11-only programs: xwayland-satellite turns X
      # windows into plain Wayland windows, so any host compositor shows them.
      with-x11 = pkgs.writeShellApplication {
        name = "with-x11";
        runtimeInputs = with pkgs; [
          coreutils
          xwayland-satellite
          xwayland
        ];
        text = ''
          # Usage: with-x11 command [args...]
          if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
            echo "with-x11: no WAYLAND_DISPLAY; start GUI programs from the host: ${name} gui [command]" >&2
            exit 1
          fi
          # Vulkan: Venus (the host's GPU through virtio-gpu) when the VM has a
          # render node, else lavapipe on the CPU. BACKPLANE_VM_VULKAN=lvp
          # forces the CPU.
          icd=lvp
          if [ "''${BACKPLANE_VM_VULKAN:-}" != lvp ]; then
            for r in /dev/dri/renderD*; do
              if [ -e "$r" ]; then icd=virtio; fi
            done
          fi
          for f in /run/opengl-driver/share/vulkan/icd.d/"$icd"_icd.*.json; do
            if [ -e "$f" ]; then export VK_DRIVER_FILES="$f"; fi
          done
          echo "with-x11: Vulkan driver: ''${VK_DRIVER_FILES:-default}" >&2
          n=0
          while [ -e "/tmp/.X11-unix/X$n" ] || [ -e "/tmp/.X$n-lock" ]; do
            n=$((n + 1))
          done
          xwayland-satellite ":$n" &
          sat=$!
          trap 'kill "$sat" 2>/dev/null || true' EXIT
          export DISPLAY=":$n"
          for _ in $(seq 1 50); do
            [ -S "/tmp/.X11-unix/X$n" ] && break
            sleep 0.1
          done
          status=0
          "$@" || status=$?
          exit "$status"
        '';
      };

      # The desktop client, connected to the local hub with its home token
      # (no pairing)
      backplane-gui = pkgs.writeShellApplication {
        name = "backplane-gui";
        runtimeInputs = with pkgs; [
          curl
          coreutils
        ];
        text = ''
          # Usage: backplane-gui [client args...] (from the host: ${name} gui)
          export BACKPLANE_NO_UPDATE=1
          token_file=${hubHome}/token
          for _ in $(seq 1 120); do
            if [ -s "$token_file" ] && curl -fsS -o /dev/null http://127.0.0.1:${toString hubPort}/; then
              exec with-x11 backplane-gpui \
                --url http://127.0.0.1:${toString hubPort} \
                --token-file "$token_file" \
                "$@"
            fi
            sleep 1
          done
          echo "backplane-gui: hub not up after 120s (journalctl -u backplane-hub)" >&2
          exit 1
        '';
      };

      hubPath =
        (with pkgs; [
          claude-code
          git
          curl
          openssh
          bashInteractive
          coreutils
          findutils
          gnugrep
          gnused
          gawk
          which
          jq
          python3
          # The hub's own scripts (the service's PATH replaces the system's):
          # perl and tar in the thread-worktree carry (commands/worktree.rs),
          # ps/kill/lsof for processes and KiCad locks, openssl for push tokens,
          # archives for tool installs, git-lfs for LFS projects, node for
          # npx-started MCP servers, ncurses for tput in terminals
          perl
          gnutar
          gzip
          xz
          zstd
          unzip
          procps
          lsof
          openssl
          git-lfs
          nodejs
          ncurses
          # Board/schematic previews rasterize SVG (vrender.rs: rsvg-convert,
          # built on Cairo) and PDFs are drawn with pdftoppm (files/scripts/pdf.sh)
          librsvg
          poppler-utils
        ])
        # Dictation converts recordings to 16 kHz PCM with ffmpeg
        ++ lib.optional voice pkgs.ffmpeg
        ++ lib.optional (kicadPkg != null) kicadPkg
        ++ lib.optional (freecadPkg != null) freecadPkg
        ++ lib.optional (solidcraftPkg != null) solidcraftPkg
        ++ extraPackages pkgs;

      hubEnv = {
        # Versions come from this flake, not from the release feed
        BACKPLANE_NO_UPDATE = "1";
        # No user systemd manager for a system service: skip the per-agent
        # `systemd-run --user --scope` probe instead of falling back to it
        BACKPLANE_NO_SCOPE = "1";
      }
      // lib.optionalAttrs (kicadPkg != null) {
        # The hub takes dirname(dirname(kicad-cli)) as the runtime's root and
        # recognises the fork by the manifest.json there (ipc.rs read_runtime),
        # so a package may point it at a kicad-cli inside its own layout
        BACKPLANE_KICAD_CLI = kicadPkg.passthru.kicadCli or "${kicadPkg}/bin/kicad-cli";
      }
      // lib.optionalAttrs (freecadPkg != null) {
        BACKPLANE_FREECAD = "${freecadPkg}/bin/FreeCADCmd";
      }
      // lib.optionalAttrs (solidcraftPkg != null) {
        # The folder holding solidcraft and solidcraft-cli
        BACKPLANE_SOLIDCRAFT = "${solidcraftPkg}/bin";
      }
      // lib.optionalAttrs voice {
        # The hub looks for the helper beside its own binary otherwise
        BACKPLANE_VOICE_BIN = "${backplane-voice}/bin/backplane-voice";
      }
      // env;

      # Runs as agent inside an ssh session (via the kit's agent-enter)
      backplane-session = pkgs.writeShellApplication {
        name = "backplane-session";
        runtimeInputs = with pkgs; [
          curl
          jq
          coreutils
          gnused
        ];
        text = ''
          # Usage: backplane-session HOST_PORT [command...]
          host_port=''${1:?usage: backplane-session HOST_PORT [command...]}
          shift
          hub=http://127.0.0.1:${toString hubPort}
          token_file=${hubHome}/token

          echo "backplane-vm: waiting for the hub (journalctl -u backplane-hub)" >&2
          up=0
          for _ in $(seq 1 120); do
            if [ -s "$token_file" ] && curl -fsS -o /dev/null "$hub/"; then
              up=1
              break
            fi
            sleep 1
          done

          if [ "$up" = 1 ]; then
            # A one-time invitation (10 minutes). Its link names the guest's
            # own addresses; keep only the secret and point it at the host
            # side of the port forward.
            if resp=$(curl -fsS -X POST \
                -H "Authorization: Bearer $(cat "$token_file")" \
                "$hub/auth/invitations"); then
              invite=$(jq -r '.link // empty' <<<"$resp" | sed -n 's/.*[#&]invite=\([^&]*\).*/\1/p')
            else
              invite=""
            fi
            if [ -n "$invite" ]; then
              echo
              echo "  Backplane: http://127.0.0.1:$host_port/"
              echo "  Pair this browser (once, valid 10 min):"
              echo "    http://127.0.0.1:$host_port/pair#invite=$invite"
              echo
            else
              echo "backplane-vm: could not create a pairing link; the UI is at http://127.0.0.1:$host_port/" >&2
            fi
          else
            echo "backplane-vm: hub not up after 120s, see: journalctl -u backplane-hub" >&2
          fi

          if [ $# -eq 0 ]; then
            exec bash -l
          fi
          exec "$@"
        '';
      };
    in
    {
      microvm = {
        volumes = [
          {
            image = "workspace/${stateDirName}/hub.img";
            label = "backplane-hub";
            mountPoint = stateDir;
            size = hubSize;
          }
        ];

        # Replaces the kit's netdev script to add the hub's port. Keep in
        # sync with agent-microvm.nix (netdev id, MAC, romfile=).
        extraArgsScript = lib.mkForce "${pkgs.writeShellScript "${name}-netdev" ''
          : "''${AGENT_VM_SSH_PORT:?set by the ${name} launcher}"
          : "''${BACKPLANE_VM_PORT:?set by the ${name} launcher}"
          echo "-netdev user,id=usernet,hostfwd=tcp:127.0.0.1:$AGENT_VM_SSH_PORT-:22,hostfwd=tcp:127.0.0.1:$BACKPLANE_VM_PORT-:${toString hubPort}" \
            "-device virtio-net-pci,netdev=usernet,mac=02:00:00:00:00:01,romfile="
          # Debug console, independent of ssh and the network: hvc0 in the
          # guest (root autologin) on a unix socket in the run dir, which only
          # the host user can open (`${name} console`)
          echo "-device virtio-serial-pci,id=dbgserial" \
            "-chardev socket,id=dbgcon,path=debug.sock,server=on,wait=off" \
            "-device virtconsole,bus=dbgserial.0,chardev=dbgcon"
          ${lib.optionalString gpu ''
            # Host GPU (see `gpu` above): needs a render node on the host.
            # egl-headless draws on it without a host window; the guest's
            # frames reach the desktop through waypipe, as without a GPU.
            if [ "''${BACKPLANE_VM_GPU:-${if gpuDefault then "1" else "0"}}" != 0 ]; then
              # BACKPLANE_VM_GPU_NODE=/dev/dri/renderD129: which GPU (default:
              # qemu takes the first render node)
              node=''${BACKPLANE_VM_GPU_NODE:-}
              if [ -n "$node" ] && [ ! -e "$node" ]; then
                echo "${name}: BACKPLANE_VM_GPU_NODE=$node does not exist; using the CPU" >&2
              elif [ -n "$node" ] || compgen -G "/dev/dri/renderD*" >/dev/null; then
                echo "${name}: GPU on ''${node:-the first render node}" >&2
                echo "-display egl-headless''${node:+,rendernode=$node}" \
                  "-device virtio-gpu-gl,blob=true,venus=on,hostmem=${gpuHostMem}"
              else
                echo "${name}: BACKPLANE_VM_GPU set but no /dev/dri/renderD* on the host; using the CPU" >&2
              fi
            fi
          ''}
          ${lib.optionalString voice ''
            # Sound card for dictation: the guest's capture is the host's
            # default PipeWire source (shows up there as a qemu stream while
            # the guest records); its playback goes to the default sink.
            # Without a PipeWire socket qemu would refuse to start: no card.
            rt=''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
            if [ "''${BACKPLANE_VM_AUDIO:-1}" != 0 ] && [ -S "$rt/''${PIPEWIRE_REMOTE:-pipewire-0}" ]; then
              echo "-audiodev pipewire,id=snd0,in.stream-name=${name}-mic,out.stream-name=${name}" \
                "-device virtio-sound-pci,audiodev=snd0"
            fi
          ''}
        ''}";
      };

      # Only reachable through slirp's forward on the host's loopback
      networking.firewall.allowedTCPPorts = [ hubPort ];

      # Root shell on the debug console (hvc0, see extraArgsScript). Only the
      # host user can reach it (socket in their run dir); root in this VM has
      # no power over the host beyond what that user already has.
      systemd.services."serial-getty@hvc0" = {
        overrideStrategy = "asDropin";
        serviceConfig.ExecStart = [
          ""
          "@${pkgs.util-linux}/sbin/agetty agetty --login-program ${pkgs.shadow}/bin/login --autologin root --noclear --keep-baud %I 115200,38400,9600 $TERM"
        ];
      };
      systemd.targets.getty.wants = [ "serial-getty@hvc0.service" ];

      # Dictation: plain ALSA on the virtio sound card (no PipeWire in the
      # guest). The helper records with `arecord -f S16_LE -r 16000 -c 1` on
      # the default device; `plug` converts from the card's own formats.
      boot.kernelModules = lib.optional voice "virtio_snd" ++ lib.optional gpu "virtio_gpu";
      environment.etc."asound.conf" = lib.mkIf voice {
        text = ''
          pcm.!default { type plug; slave.pcm "hw:0" }
          ctl.!default { type hw; card 0 }
        '';
      };
      # /dev/snd/*: the hub (and so its voice helper) runs as agent
      users.users.agent.extraGroups =
        lib.optional voice "audio"
        # render node of the host's GPU (see `gpu`)
        ++ lib.optionals gpu [
          "render"
          "video"
        ];

      # Mesa (lavapipe: Vulkan on the CPU, Venus: on the host's GPU) for the
      # desktop client
      hardware.graphics.enable = graphics;

      # Host GPU: the kit's base module blacklists drm unless
      # microvm.graphics.enable (which would add its own display and USB
      # devices), so load it here; render node access for the agent user
      boot.blacklistedKernelModules = lib.mkIf gpu (lib.mkForce [
        "rfkill"
        "intel_pstate"
      ]);

      # For prebuilt programs the hub may download itself, e.g. Settings ->
      # CAD -> Install KiCad (Backplane's KiCad fork); untested
      programs.nix-ld.enable = true;

      # The hub image is in the workspace, which the guest also sees over 9p.
      # Cover it so no guest process (agents included) can touch the file
      # that is mounted as a block device at the same time.
      systemd.services.backplane-hide-state = {
        description = "Hide the hub image in the shared workspace";
        wantedBy = [ "multi-user.target" ];
        requires = [ "agent-ctl.service" ];
        after = [ "agent-ctl.service" ];
        before = [
          "sshd.service"
          "backplane-hub.service"
        ];
        path = [ pkgs.util-linux ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ws=$(cat ${ctlDir}/workspace)
          for d in "/mnt/workspace/${stateDirName}" "$ws/${stateDirName}"; do
            if [ -d "$d" ] && ! mountpoint -q "$d"; then
              mount -t tmpfs -o size=64k,mode=0555 backplane-vm-state "$d"
            fi
          done
        '';
      };

      systemd.services.backplane-hub = {
        description = "Backplane hub";
        wantedBy = [ "multi-user.target" ];
        requires = [ "agent-ctl.service" ];
        wants = [ "network-online.target" ];
        after = [
          "agent-ctl.service"
          "backplane-hide-state.service"
          "network-online.target"
        ];
        unitConfig.RequiresMountsFor = [
          stateDir
          ctlDir
        ];
        path = hubPath;
        environment = hubEnv;
        serviceConfig = {
          User = "agent";
          Group = "users";
          # "+": as root, for the fresh volume's root directory
          ExecStartPre = "+${pkgs.writeShellScript "backplane-hub-dirs" ''
            ${pkgs.coreutils}/bin/chown agent:users ${stateDir}
            ${pkgs.coreutils}/bin/install -d -o agent -g users -m 0700 ${hubHome}
          ''}";
          Restart = "on-failure";
          RestartSec = 3;
          # Agents run as children; stop them with the hub
          KillMode = "control-group";
        };
        # Same $HOME and working directory as the ssh sessions (agent-enter),
        # so ~/.claude (shared with the host) is where claude looks.
        script = ''
          HOME=$(cat ${ctlDir}/home)
          export HOME
          export CLAUDE_CONFIG_DIR="$HOME/.claude"
          cd "$(cat ${ctlDir}/workspace)"
          exec ${backplane}/bin/backplane-hub \
            --home ${hubHome} \
            --port ${toString hubPort} \
            --host 0.0.0.0 \
            --no-tailscale \
            --version-string ${backplane.version} \
            --foreground
        '';
      };

      environment.systemPackages = [
        backplane
        backplane-session
      ]
      ++ lib.optionals graphics [
        backplane-gpui
        backplane-gui
        with-x11
        pkgs.waypipe
      ]
      ++ lib.optionals voice [
        backplane-voice
        pkgs.alsa-utils
      ]
      ++ hubPath;
    };

  vm = kit.mkAgentMicroVM {
    inherit
      name
      uid
      vcpu
      mem
      overlaySize
      env
      hostStore
      ;
    packages = sandboxPackages;
    domains = sandboxDomains;
    extraModules = [ backplaneModule ] ++ extraModules;
  };

  inherit (vm.nixosConfiguration) pkgs;

  # Host side: picks the hub port, guards the workspace's hub image against
  # two VMs at once, and starts the kit's launcher with backplane-session.
  launcher = pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = with pkgs; [
      coreutils
      util-linux
      socat
      openssh
      waypipe
      e2fsprogs.fuse2fs
      sshfs
    ];
    text = ''
      # Usage: ${name} [command...]       boot a VM for $AGENT_VM_WORKSPACE (default: $PWD)
      #        ${name} list | attach ...  as the agent VM launcher
      #        ${name} console [run.X]    root shell on the VM's debug console
      #                                   (no ssh needed; leave with Ctrl-])
      #        ${name} gui [command...]   the desktop client (default) or another
      #                                   GUI program from the VM, via waypipe
      #        ${name} mount [--rw] [--path P] [DIR]
      #                                   read-only by default; Ctrl-C unmounts.
      #                                   VM running: its file system (P, default /)
      #                                   via sshfs. Else: the hub image via fuse2fs.
      #   Without a command: waits for the hub, prints a pairing link for
      #   http://127.0.0.1:<port>/ and opens a shell; exiting it stops the VM.
      #   BACKPLANE_VM_PORT: host port for the web UI (default ${toString defaultHostPort},
      #   else a free one). Hub state: <workspace>/${stateDirName}/hub.img
      base="''${XDG_CACHE_HOME:-$HOME/.cache}/${name}"

      # The running (ssh-ready) VM for a workspace
      find_run() {
        local d
        for d in "$base"/run.*; do
          if [ -f "$d/ready" ] && [ "$(cat "$d/ctl/workspace" 2>/dev/null)" = "$1" ]; then
            echo "$d"
            return 0
          fi
        done
        return 1
      }

      # waypipe over the VM's ssh: the remote side runs `waypipe server`,
      # whose Wayland socket the program in the VM uses. --no-gpu: the VM has
      # no GPU, buffers travel as shared memory.
      gui_in() {
        local d=$1 cmd="agent-enter" arg
        shift
        if [ $# -eq 0 ]; then
          set -- backplane-gui
        else
          set -- with-x11 "$@"
        fi
        # BACKPLANE_VM_GUI_SIZE=WxH: the client's window size in logical px
        # (the client's own default is 1400x900). The VM's ssh does not pass
        # the host's environment, so it is set in front of the command.
        if [ -n "''${BACKPLANE_VM_GUI_SIZE:-}" ]; then
          set -- env "BACKPLANE_GPUI_SIZE=$BACKPLANE_VM_GUI_SIZE" "$@"
        fi
        # BACKPLANE_VM_VULKAN=lvp: with-x11 uses the CPU driver (see there)
        if [ -n "''${BACKPLANE_VM_VULKAN:-}" ]; then
          set -- env "BACKPLANE_VM_VULKAN=$BACKPLANE_VM_VULKAN" "$@"
        fi
        for arg in "$@"; do
          cmd+=" $(printf '%q' "$arg")"
        done
        # BACKPLANE_VM_WAYPIPE_ARGS: extra waypipe options to try (e.g.
        # "--compress none", "--video=sw"), word-split on purpose
        # BACKPLANE_VM_WAYPIPE_DMABUF=1: let waypipe pass GPU buffers (dmabuf)
        # instead of --no-gpu, so Xwayland in the VM gets glamor/DRI3, which
        # Vulkan needs to present on X11 (needs the host GPU, see `gpu`)
        nogpu=--no-gpu
        if [ "''${BACKPLANE_VM_WAYPIPE_DMABUF:-0}" != 0 ]; then nogpu=; fi
        # shellcheck disable=SC2086
        exec waypipe $nogpu ''${BACKPLANE_VM_WAYPIPE_ARGS:-} ssh -i "$d/ssh_key" -p "$(cat "$d/port")" \
          -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
          -o LogLevel=ERROR -o IdentitiesOnly=yes \
          agent@127.0.0.1 "$cmd"
      }

      case "''${1:-}" in
        gui)
          shift
          if [ -z "''${WAYLAND_DISPLAY:-}" ]; then
            echo "${name}: gui needs a Wayland session (WAYLAND_DISPLAY is empty)" >&2
            exit 1
          fi
          ws=$(realpath "''${AGENT_VM_WORKSPACE:-$PWD}")
          if ! d=$(find_run "$ws"); then
            echo "${name}: no running VM for $ws (${name} list)" >&2
            exit 1
          fi
          gui_in "$d" "$@"
          ;;
        list | attach)
          exec ${vm.launcher}/bin/${name} "$@"
          ;;
        console)
          if [ -n "''${2:-}" ]; then
            sock="$base/$2/debug.sock"
          else
            # The newest VM that has one, booted or not
            sock=""
            for s in "$base"/run.*/debug.sock; do
              if [ -S "$s" ] && { [ -z "$sock" ] || [ "$s" -nt "$sock" ]; }; then
                sock=$s
              fi
            done
          fi
          if [ -z "$sock" ] || [ ! -S "$sock" ]; then
            echo "${name}: no debug console found (is a VM running? ${name} list)" >&2
            exit 1
          fi
          echo "${name}: $sock (leave with Ctrl-]; press Enter for a prompt)" >&2
          exec socat -,raw,echo=0,escape=0x1d "UNIX-CONNECT:$sock"
          ;;
        mount)
          shift
          opts=ro
          remote=""
          while [ $# -gt 0 ]; do
            case "$1" in
              --rw) opts=rw; shift ;;
              --path) remote=''${2:?--path needs a directory in the VM}; shift 2 ;;
              -*) echo "${name}: mount [--rw] [--path DIR_IN_VM] [MOUNTPOINT]" >&2; exit 2 ;;
              *) break ;;
            esac
          done
          ws=$(realpath "''${AGENT_VM_WORKSPACE:-$PWD}")
          if d=$(find_run "$ws"); then
            # A VM runs: its file system over its ssh connection (sftp, as
            # agent). Live and safe, since only the guest kernel writes; but
            # the hub may have its files open, so write with care.
            remote=''${remote:-/}
            dir=''${1:-''${XDG_RUNTIME_DIR:-/tmp}/${name}-vm}
            how="sshfs agent@VM:$remote"
          else
            if [ -n "$remote" ]; then
              echo "${name}: no VM runs for $ws: only the hub image can be mounted (no --path)" >&2
              exit 1
            fi
            img="$ws/${stateDirName}/hub.img"
            if [ ! -f "$img" ]; then
              echo "${name}: no VM runs for $ws, and there is no hub image at $img" >&2
              exit 1
            fi
            dir=''${1:-''${XDG_RUNTIME_DIR:-/tmp}/${name}-hub}
            how="fuse2fs $img"
          fi
          mkdir -p "$dir"
          if mountpoint -q "$dir"; then
            echo "${name}: $dir is already a mount point (stale? fusermount3 -u $dir)" >&2
            exit 1
          fi
          echo "${name}: $how on $dir ($opts); Ctrl-C unmounts" >&2
          status=0
          if [ -n "''${d:-}" ]; then
            # The VM's end ends this too (keepalives), instead of a hanging mount
            sshfs "agent@127.0.0.1:$remote" "$dir" -f \
              -p "$(cat "$d/port")" \
              -o "$opts,IdentityFile=$d/ssh_key,IdentitiesOnly=yes" \
              -o StrictHostKeyChecking=no,UserKnownHostsFile=/dev/null,LogLevel=ERROR \
              -o ServerAliveInterval=5,ServerAliveCountMax=3 || status=$?
          else
            if [ "$opts" = rw ]; then
              echo "${name}: fuse2fs writes without the journal: unmount with Ctrl-C, don't kill it" >&2
            fi
            # Under the VM's lock: no VM can boot on the image while it is
            # mounted here (two ext4 drivers on one image would corrupt it).
            # fuse2fs in the foreground holds the lock until it unmounts.
            flock -n -E 75 "$ws/${stateDirName}/lock" \
              fuse2fs "$img" "$dir" -f -o "$opts" || status=$?
            if [ "$status" = 75 ]; then
              echo "${name}: the image is in use: a VM for $ws is starting, or it is mounted already" >&2
            fi
          fi
          rmdir "$dir" 2>/dev/null || true
          exit "$status"
          ;;
      esac

      workspace=$(realpath "''${AGENT_VM_WORKSPACE:-$PWD}")
      export AGENT_VM_WORKSPACE="$workspace"
      state="$workspace/${stateDirName}"
      mkdir -p "$state"

      port_in_use() {
        (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
      }
      if [ -n "''${BACKPLANE_VM_PORT:-}" ]; then
        port=$BACKPLANE_VM_PORT
        if port_in_use "$port"; then
          echo "${name}: 127.0.0.1:$port is already in use" >&2
          exit 1
        fi
      else
        port=${toString defaultHostPort}
        tries=0
        while port_in_use "$port"; do
          tries=$((tries + 1))
          if [ "$tries" -gt 100 ]; then
            echo "${name}: found no free port for the hub" >&2
            exit 1
          fi
          port=$((40000 + RANDOM % 20000))
        done
      fi
      export BACKPLANE_VM_PORT="$port"

      if [ $# -eq 0 ]; then
        set -- backplane-session "$port"
      fi

      echo "${name}: hub state $state/hub.img, web UI on http://127.0.0.1:$port/" >&2
      # -o: the lock stays with flock itself, so nothing the launcher
      # daemonizes (the kit's nix cache proxy) keeps holding it.
      # The desktop client, once the VM is up (log: $state/gui.log)
      gui_pid=""
      ${pkgs.lib.optionalString graphics ''
        if [ "''${BACKPLANE_VM_GUI:-1}" != 0 ] && [ -n "''${WAYLAND_DISPLAY:-}" ]; then
          (
            for _ in $(seq 1 400); do
              if run_dir=$(find_run "$workspace"); then
                gui_in "$run_dir"
              fi
              sleep 1
            done
          ) >"$state/gui.log" 2>&1 </dev/null &
          gui_pid=$!
          echo "${name}: the desktop client opens once the VM is up (log: $state/gui.log; again: ${name} gui)" >&2
        fi
      ''}

      status=0
      flock -n -o -E 75 "$state/lock" ${vm.launcher}/bin/${name} "$@" || status=$?
      if [ -n "$gui_pid" ]; then
        kill "$gui_pid" 2>/dev/null || true
      fi
      if [ "$status" = 75 ]; then
        echo "${name}: the hub image of $workspace is in use: a VM runs (${name} list), or ${name} mount has it" >&2
      fi
      exit "$status"
    '';
  };
in
{
  inherit (vm) nixosConfiguration runner;
  inherit launcher;
  inherit (backplanePackages pkgs) backplane backplane-gpui backplane-voice;
}
