//! Compiles the generated parser, `src/parser.c`, into the crate.

fn main() {
    let source = std::path::Path::new("src");
    let parser = source.join("parser.c");
    cc::Build::new()
        .std("c11")
        .include(source)
        .file(&parser)
        .compile("tree-sitter-resin");
    println!("cargo:rerun-if-changed={}", parser.display());
}
