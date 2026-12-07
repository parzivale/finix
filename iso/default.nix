# minimal finix live iso
#
# usage:
#   nix-build iso
#   qemu-system-x86_64 -m 2048 -cdrom result/iso/*.iso -nic user,model=virtio-net-pci
#
# 512MB of ram is enough to boot and reach the network, `nix run` and friends
# keep everything they download in ram and evaluating nixpkgs needs ~1GB+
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
