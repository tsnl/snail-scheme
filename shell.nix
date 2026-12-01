# The tools for building and testing, from the nixpkgs revision pinned in
# npins/sources.json (`npins update nixpkgs` moves it).
{
  sources ? import ./npins,
  pkgs ? import sources.nixpkgs { },
}:

pkgs.mkShell {
  packages = with pkgs; [
    git
    coreutils
    nixfmt
    npins
    rustup
    nodejs_26
    tree-sitter
  ];
}
