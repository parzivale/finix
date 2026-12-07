# minimal finix live iso
#
# usage:
#   nix-build iso
#   qemu-system-x86_64 -m 512 -cdrom result/iso/*.iso -nic user,model=virtio-net-pci
{
  pkgs ?
    let
      sources = import ../lon.nix;
    in
    import sources.nixpkgs { },
}:
let
  eval = pkgs.lib.evalModules {
    class = "nixos";
    modules = [
      ./configuration.nix
      { nixpkgs.pkgs = pkgs; }
    ];
  };
in
eval.config.system.build.isoImage
// {
  inherit (eval) config options;
}
