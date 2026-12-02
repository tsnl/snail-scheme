{
  sources ? import ./npins,
  pkgs ? import sources.nixpkgs { },
}:

let
  linux = pkgs.stdenv.hostPlatform.isLinux;
  lavapipe = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";
in
pkgs.mkShell {
  LD_LIBRARY_PATH = pkgs.lib.optionalString linux (pkgs.lib.makeLibraryPath [ pkgs.vulkan-loader ]);
  VK_ADD_DRIVER_FILES = pkgs.lib.optionalString linux lavapipe;
  packages =
    with pkgs;
    [
      npins
      git
      git-filter-repo
      coreutils
      gnumake
      nixfmt
      nodejs_26
      mdbook
      python3
      tree-sitter
      binaryen
      chromium
      blender
    ];
}
