{
  description = "zigame: AI-first game engine and editor in Zig";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs, ... }:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs { inherit system; };

      # Zig itself is NOT from nixpkgs: the repo pins a Zig master build in
      # .zigversion and `tools/zig` runs it from ~/.zig (`tools/zig_bump.sh`
      # installs it). Nothing here is linked at build time either: SDL3 is built
      # from source and wgpu-native is a prebuilt archive, and both dlopen their
      # system libraries at run time, which NixOS keeps off the default search
      # path. So the shell's job is LD_LIBRARY_PATH.
      runtimeLibs = with pkgs; [
        # wgpu-native
        vulkan-loader
        libGL
        # SDL3 video: Wayland first, X11 as the fallback
        wayland
        libxkbcommon
        libdecor
        libdrm
        libgbm
        libx11
        libxext
        libxcursor
        libxi
        libxfixes
        libxrandr
        libxscrnsaver
        # SDL3 and miniaudio audio, SDL3 input and desktop integration
        alsa-lib
        libpulseaudio
        pipewire
        systemd # libudev
        dbus
      ];
    in
    {
      devShells.${system}.default = pkgs.mkShell {
        packages = with pkgs; [
          git
          minisign # tools/zig_bump.sh checks a mirror's Zig against Zig's signature
          # `tools/zig build web-test` runs the core tier under Node's WASI (22+). Not
          # nixpkgs' 22.23.4: its V8 segfaults on the job-system tests (2026-10-27).
          nodejs_24
          python3
          vulkan-tools # vulkaninfo: which adapter wgpu will see
          xvfb-run # a headless X server for a GPU-less smoke run
          # The art pipeline (docs/ASSETS.md): nixpkgs' Blender is the 5.2.2 the
          # engine pins, found on PATH, so the tests that run a real Blender run
          # here instead of skipping (a downloaded generic build needs nix-ld).
          blender
          ffmpeg # `zigame capture` joins the frames into capture.mp4 when it is on PATH
          jq # tools/mac/sign_release_test.sh (verify.sh's mac-sign step) reads runtimes.json with it
        ];
        LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath runtimeLibs;
        shellHook = ''
          tools/zig version >/dev/null 2>&1 || echo "zigame: the pinned Zig is missing; run tools/zig_bump.sh"
        '';
      };
    };
}
