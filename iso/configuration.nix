# minimal finix live system
#
# deliberately does *not* import `nixosModules.default` - only the modules
# required to boot, get a shell and reach the network are imported.
#
# the entire nix store is packed into a squashfs which is shipped as a
# second initrd, so the iso needs no cdrom/usb/disk drivers at all: the
# bootloader loads everything into ram and the initrd loop mounts it.
{
  config,
  pkgs,
  lib,
  ...
}:
let
  kernel = config.boot.kernelPackages.kernel;

  # kernel modules loaded in the initrd: mounting the store, and the hardware
  # clock - without it the clock starts at 2000-01-01 and tls fails
  storeModules = [
    "squashfs"
    "loop"
  ]
  ++ lib.optional pkgs.stdenv.hostPlatform.isx86 "rtc_cmos";

  # writable nix store on top of the squashfs
  nixModules = [ "overlay" ];

  # wired network drivers - virtual machines and the most common nics
  networkModules = [
    # raw sockets, required by dhcp clients
    "af_packet"

    # virtual
    "virtio_net"
    "virtio_pci"
    "e1000"
    "e1000e"
    "vmxnet3"
    "hv_netvsc"
    "8139cp"
    "8139too"
    "ne2k-pci"
    "pcnet32"

    # physical
    "igb"
    "igc"
    "ixgbe"
    "r8169"
    "tg3"
    "bnx2"
    "atl1c"
    "alx"

    # usb ethernet
    "cdc_ether"
    "r8152"
    "asix"
    "ax88179_178a"
  ];

  # enough to use a usb keyboard on the console
  inputModules = [
    "xhci_pci"
    "ehci_pci"
    "ohci_pci"
    "uhci_hcd"
    "usbhid"
    "hid_generic"
    "atkbd"
    "i8042"
  ];

  # only ship the handful of kernel modules we actually need instead of the
  # whole (~100MB) module tree
  modulesClosure = pkgs.makeModulesClosure {
    rootModules = storeModules ++ nixModules ++ networkModules ++ inputModules;
    kernel = kernel.modules or kernel;
    firmware = config.hardware.firmware;
    allowMissing = true;
  };

  # makeModulesClosure strips the depmod hints, which are needed to use the
  # result as a module tree again (e.g. for the initrd)
  modulesTree = pkgs.runCommand "${kernel.name}-modules-minimal" { } ''
    cp -r --no-preserve=mode ${modulesClosure} $out
    rm $out/insmod-list
    for f in modules.order modules.builtin modules.builtin.modinfo; do
      cp ${kernel.modules or kernel}/lib/modules/${kernel.modDirVersion}/$f $out/lib/modules/${kernel.modDirVersion}/
    done
  '';

  # the squashed nix store. the kernel and initrd are left out: they are only
  # needed by the bootloader, which loads them straight from the iso
  storeSquashfs =
    pkgs.runCommand "finix-store.squashfs"
      {
        nativeBuildInputs = [ pkgs.squashfsTools ];
        closure = pkgs.closureInfo { rootPaths = [ config.system.topLevel ]; };
        exclude = [
          "${kernel}"
          "${config.boot.initrd.package}"
        ];
        unsafeDiscardReferences.out = true;
        __structuredAttrs = true;
      }
      ''
        printf '%s\n' "''${exclude[@]}" > exclude
        grep -vxF -f exclude $closure/store-paths > store-paths

        # nix database registration for the store paths on the image. the
        # excluded paths, and any references to them, are dropped so that the
        # database stays consistent with what is actually in the store
        awk 'NR == FNR { ex[$0] = 1; next }
          {
            path = $0; getline hash; getline size; getline deriver; getline n
            refs = ""; count = 0
            for (i = 0; i < n; i++) { getline ref; if (!(ref in ex)) { refs = refs ref "\n"; count++ } }
            if (!(path in ex)) printf "%s\n%s\n%s\n%s\n%d\n%s", path, hash, size, deriver, count, refs
          }' exclude $closure/registration > nix-path-registration

        SOURCE_DATE_EPOCH=0 mksquashfs nix-path-registration $(cat store-paths) $out \
          -no-hardlinks -keep-as-directory -all-root -root-mode 0755 \
          -b 1M -comp xz -Xdict-size 100% ${lib.optionalString pkgs.stdenv.hostPlatform.isx86 "-Xbcj x86"} \
          -processors $NIX_BUILD_CORES
      '';

  # second initrd containing nothing but the squashed nix store
  storeInitrd = pkgs.runCommand "finix-store-initrd" { nativeBuildInputs = [ pkgs.cpio ]; } ''
    mkdir root
    cp ${storeSquashfs} root/nix-store.squashfs
    cd root
    echo nix-store.squashfs | cpio -o -H newc --reproducible > $out
  '';

  # a statically linked nix (cached by hydra) is a fraction of the size of the
  # regular one, which drags in boost and icu (~50MB). the package also holds
  # on to all its static libraries, so only the binary is kept
  nixStatic =
    let
      nix = pkgs.pkgsStatic.nix;
    in
    pkgs.runCommand nix.name
      {
        nativeBuildInputs = [ pkgs.buildPackages.binutils-unwrapped ];
        meta.mainProgram = "nix";
        passthru = { inherit (nix) version; };
      }
      ''
        mkdir -p $out/bin
        old=$(dirname $(dirname $(readlink -f ${nix}/bin/nix)))
        [ ''${#old} -eq ''${#out} ] || { echo "store path length mismatch"; exit 1; }

        # point the self reference (nix's bin dir) at the new output
        sed "s|$old|$out|g" ${nix}/bin/nix > $out/bin/nix
        chmod +x $out/bin/nix
        strip $out/bin/nix
        for f in ${nix}/bin/*; do
          [ "$(basename $f)" = nix ] || ln -s nix $out/bin/$(basename $f)
        done
      '';

  limine = pkgs.limine.override { buildCDs = true; };

  limineConf = pkgs.writeText "limine.conf" ''
    timeout: 0

    /finix
        protocol: linux
        path: boot():/boot/kernel
        module_path: boot():/boot/initrd
        module_path: boot():/boot/store
        cmdline: ${toString config.boot.kernelParams} init=${config.system.topLevel}/init
  '';

  isoImage =
    pkgs.runCommand "finix-minimal.iso"
      {
        nativeBuildInputs = [
          limine
          pkgs.dosfstools
          pkgs.mtools
          pkgs.xorriso
        ];
      }
      ''
        mkdir -p iso/boot/limine
        cp ${kernel}/${pkgs.stdenv.hostPlatform.linux-kernel.target} iso/boot/kernel
        cp ${config.boot.initrd.package}/initrd iso/boot/initrd
        cp ${storeInitrd} iso/boot/store

        cp ${limineConf} iso/boot/limine/limine.conf
        cp ${limine}/share/limine/limine-bios.sys \
           ${limine}/share/limine/limine-bios-cd.bin \
           iso/boot/limine/

        # limine ships a 16MB, mostly empty, efi system partition image - build a
        # right sized one containing nothing but the efi binary instead
        efi=${limine}/share/limine/BOOTX64.EFI
        size=$(( ($(stat -c %s $efi) / 1024) + 256 ))
        mkfs.vfat -C iso/boot/limine/efi.img $size
        mmd -i iso/boot/limine/efi.img ::/EFI ::/EFI/BOOT
        mcopy -i iso/boot/limine/efi.img $efi ::/EFI/BOOT/BOOTX64.EFI

        mkdir -p $out/iso
        xorriso -as mkisofs -R -r -J \
          -V FINIX \
          -b boot/limine/limine-bios-cd.bin \
          -no-emul-boot -boot-load-size 4 -boot-info-table \
          --efi-boot boot/limine/efi.img \
          -efi-boot-part --efi-boot-image --protective-msdos-label \
          iso -o $out/iso/finix-minimal.iso

        limine bios-install $out/iso/finix-minimal.iso
      '';
in
{
  imports = [
    ../modules/boot
    ../modules/environment
    ../modules/filesystems/options.nix
    ../modules/filesystems/special.nix
    ../modules/filesystems/tmpfs.nix
    ../modules/finit
    ../modules/misc
    ../modules/networking
    ../modules/nixos/ca.nix
    ../modules/nixos/ids.nix
    ../modules/nixpkgs
    ../modules/programs/coreutils
    ../modules/programs/plymouth
    ../modules/providers/bootloader
    ../modules/providers/scheduler
    ../modules/services/dhcpcd
    ../modules/services/keventd
    ../modules/services/mdevd
    ../modules/services/nix-daemon
    ../modules/services/sysklogd
    ../modules/services/udev
    ../modules/system/activation
    ../modules/system/activation/specialisation.nix
    ../modules/users
  ];

  options.system.build.isoImage = lib.mkOption {
    type = lib.types.package;
    readOnly = true;
    description = "minimal bootable iso image";
  };

  # normally declared by ../modules/hardware, which pulls in graphics, nvidia, ...
  # no firmware is shipped
  options.hardware.firmware = lib.mkOption {
    type = with lib.types; listOf package;
    default = [ ];
    apply =
      list:
      pkgs.buildEnv {
        name = "firmware";
        paths = list;
        pathsToLink = [ "/lib/firmware" ];
      };
  };

  # filesystem types used by the live system, not covered by any finix module
  options.boot.initrd.supportedFilesystems.squashfs.enable = lib.mkEnableOption "squashfs";
  options.boot.supportedFilesystems.squashfs.enable = lib.mkEnableOption "squashfs";

  config = {
    system.build.isoImage = isoImage;

    networking.hostName = "finix";

    # the last console= becomes /dev/console - prefer the screen over serial
    boot.kernelParams = [
      "console=ttyS0,115200"
      "console=tty0"
    ];

    boot.initrd.kernelModules = lib.mkForce storeModules;
    boot.initrd.availableKernelModules = lib.mkForce storeModules;
    boot.kernelModules = lib.mkForce [ ];
    boot.initrd.compressor = "xz";
    system.modulesTree = lib.mkForce [ modulesTree ];

    fileSystems."/" = {
      fsType = "tmpfs";
      options = [ "mode=0755" ];
    };

    fileSystems."/nix/store" = {
      device = "/nix-store.squashfs";
      fsType = "squashfs";
      options = [
        "loop"
        "ro"
      ];
      neededForBoot = true;
    };

    environment.etc.fstab.text = ''
      # all filesystems are mounted by the initrd
    '';

    # root shells on the screen and the serial port, no getty/login/pam needed
    finit.ttys =
      lib.genAttrs
        [
          "tty1"
          "ttyS0"
        ]
        (device: {
          inherit device;
          nologin = true;
          nowait = true;
        });

    services.mdevd.enable = true;
    services.sysklogd.enable = true;
    services.dhcpcd.enable = true;

    # replaces the perl based /etc activation script
    system.activation.scripts.etc = lib.mkForce (
      lib.stringAfter [ "users" ] (
        lib.concatMapStrings (
          entry:
          let
            target = lib.escapeShellArg "/etc/${entry.target}";
          in
          if
            lib.elem entry.mode [
              "symlink"
              "direct-symlink"
            ]
          then
            ''
              mkdir -p "$(dirname ${target})"
              ln -sfn ${lib.escapeShellArg "${entry.source}"} ${target}
            ''
          else
            ''
              install -D -m ${entry.mode} -o ${entry.user} -g ${entry.group} ${lib.escapeShellArg "${entry.source}"} ${target}
            ''
        ) (lib.filter (entry: entry.enable) (lib.attrValues config.environment.etc))
      )
    );

    # only coreutils is needed by the remaining activation scripts
    system.activation.path = lib.mkForce [ config.programs.coreutils.package ];

    # there is no login(1) to set a PATH for the console shell
    environment.etc."profile.d/path.sh".text = ''
      export PATH=/run/current-system/sw/bin
    '';

    # busybox provides a shell, ip, ping, wget, nslookup, vi, ...
    environment.binsh = "${pkgs.busybox}/bin/sh";
    users.users.root.shell = lib.mkForce "/bin/sh";

    # trim the default package set down to what is needed to reach the network
    environment.systemPackages = lib.mkForce [
      config.programs.coreutils.package
      config.finit.package
      config.services.dhcpcd.package
      config.services.nix-daemon.package
      pkgs.kmod
      pkgs.busybox
    ];

    # tls for busybox wget (and nix)
    security.pki.installCACerts = true;

    services.nix-daemon = {
      enable = true;
      package = nixStatic;
      nrBuildUsers = 4;
      settings.experimental-features = [
        "nix-command"
        "flakes"
      ];
    };

    # mount a ram backed overlay over the read only squashfs store and register
    # its contents in the nix database
    finit.tasks.nix-store-setup = {
      description = "setting up writable nix store";
      runlevels = "S";
      command = pkgs.writeShellScript "nix-store-setup" ''
        set -e
        export PATH=${
          lib.makeBinPath [
            config.programs.coreutils.package
            pkgs.kmod
            pkgs.util-linux
            config.services.nix-daemon.package
          ]
        }

        modprobe overlay
        mkdir -p /nix/.rw-store/store /nix/.rw-store/work
        mount -t overlay overlay \
          -o lowerdir=/nix/store,upperdir=/nix/.rw-store/store,workdir=/nix/.rw-store/work \
          /nix/store

        nix-store --load-db < /nix/store/nix-path-registration
      '';
    };

    finit.services.nix-daemon.conditions = lib.mkForce [
      "service/syslogd/ready"
      "task/nix-store-setup/success"
    ];
  };
}
