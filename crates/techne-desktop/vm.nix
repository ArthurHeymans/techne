# A disposable login seat. Run the local debug build, not a nested compositor.
{ nixpkgs, system, windowLibs }:
(nixpkgs.lib.nixosSystem {
  inherit system;
  modules = [
    "${nixpkgs}/nixos/modules/virtualisation/qemu-vm.nix"
    ({ pkgs, lib, ... }: {
      system.stateVersion = "26.05";
      networking.useDHCP = false;
      networking.hostName = "techne-kms";
      virtualisation = {
        memorySize = 4096;
        cores = 4;
        diskImage = null;
        qemu.package = pkgs.qemu;
        qemu.networkingOptions = lib.mkForce [ "-nic none" ];
        qemu.options = [
          "-vga none" "-device virtio-vga-gl,id=gpu,max_outputs=2,xres=1280,yres=800"
          "-device qemu-xhci" "-device usb-tablet" "-serial stdio"
          ''-display "egl-headless,rendernode=$TECHNE_RENDER_NODE"''
          ''-monitor "unix:$TECHNE_MONITOR,server=on,wait=off"''
        ];
        sharedDirectories = {
          # The Linux VM runner already quotes each source in readlink.
          bin = { source = "$TECHNE_ROOT/target/debug"; target = "/techne/bin"; };
          packages = { source = "$TECHNE_ROOT/packages"; target = "/techne/packages"; };
          lisp = { source = "$TECHNE_ROOT/lisp"; target = "/techne/lisp"; };
        };
      };
      boot.kernelParams = [ "video=Virtual-2:1024x768e" "systemd.show_status=no" ];
      virtualisation.qemu.consoles = [ "tty0" "ttyS0,115200n8" ];
      systemd.services."serial-getty@ttyS0".enable = false;
      boot.kernelModules = [ "virtio_gpu" ];
      hardware.graphics.enable = true;
      security.polkit.enable = true;
      environment.systemPackages = [ pkgs.foot pkgs.wayland-utils ];
      fonts.packages = [ pkgs.dejavu_fonts ];
      users.users.tester.isNormalUser = true;
      systemd.services."getty@tty1".enable = false;
      systemd.services.techne = {
        conflicts = [ "getty@tty1.service" ];
        wantedBy = [ "multi-user.target" ];
        after = [ "systemd-logind.service" "systemd-user-sessions.service" "systemd-udev-settle.service" ];
        wants = [ "systemd-udev-settle.service" ];
        environment = {
          LD_LIBRARY_PATH = lib.makeLibraryPath windowLibs;
          TECHNE_LISP_DIR = "/techne/lisp";
          LIBSEAT_BACKEND = "logind";
          VK_DRIVER_FILES = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";
          WGPU_BACKEND = "vulkan";
          XDG_SESSION_TYPE = "wayland";
        };
        path = [ pkgs.foot pkgs.wayland-utils pkgs.bashInteractive pkgs.coreutils ];
        serviceConfig = {
          User = "tester";
          PAMName = "login";
          TTYPath = "/dev/tty1";
          StandardInput = "tty-force";
          StandardOutput = "journal";
          StandardError = "file:/dev/ttyS0";
          WorkingDirectory = "/home/tester";
          ExecStart = "/techne/bin/techne desktop --kms /dev/dri/card0 -- ${pkgs.foot}/bin/foot --font=DejaVuSansMono --working-directory=/tmp/shared";
        };
      };
    })
  ];
}).config.system.build.vm
