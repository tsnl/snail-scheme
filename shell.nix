{
  sources ? import ./npins,
  pkgs ? import sources.nixpkgs { },
  # Blender, Chromium and the Vulkan drivers. Nothing that `make` or the tests
  # run uses them, so CI passes false and enters a much smaller shell.
  withGraphics ? true,
}:

let
  linux = pkgs.stdenv.hostPlatform.isLinux;
  lavapipe = "${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";
in
# What `make` and the tests run: uv with Python for the compiler, tree-sitter
# to generate the parser, Binaryen to assemble and optimize the Wasm, and Node
# to run it. CI enters this same shell.
pkgs.mkShell (
  {
    packages =
      with pkgs;
      [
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
      ]
      ++ lib.optionals withGraphics [
        chromium
        blender
      ];
  }
  // pkgs.lib.optionalAttrs (withGraphics && linux) {
    LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [ pkgs.vulkan-loader ];
    VK_ADD_DRIVER_FILES = lavapipe;
  }
)
