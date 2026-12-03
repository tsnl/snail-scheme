{
  sources ? import ./npins,
  pkgs ? import sources.nixpkgs { },
}:

# What `make` and the tests run: uv with Python for the compiler, tree-sitter
# to generate the parser, Binaryen to assemble and optimize the Wasm, and Node
# to run it. CI enters this same shell.
pkgs.mkShell {
  packages = with pkgs; [
    npins
    git
    coreutils
    gnumake
    nixfmt
    nodejs_26
    python3
    uv
    tree-sitter
    binaryen
  ];
}
