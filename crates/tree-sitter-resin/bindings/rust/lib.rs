//! The grammar of Resin for the [tree-sitter] parsing library.
//!
//! [`LANGUAGE`] is handed to a `tree_sitter::Parser`; the compiler and the
//! editors read the same trees.
//!
//! [tree-sitter]: https://tree-sitter.github.io/

use tree_sitter_language::LanguageFn;

unsafe extern "C" {
    fn tree_sitter_resin() -> *const ();
}

/// The language, as generated into `src/parser.c`.
pub const LANGUAGE: LanguageFn = unsafe { LanguageFn::from_raw(tree_sitter_resin) };

/// Every node's kind, fields and children, as `tree-sitter generate` wrote
/// them to `src/node-types.json`.
pub const NODE_TYPES: &str = include_str!("../../src/node-types.json");

/// The query that colours a Resin file in an editor.
pub const HIGHLIGHTS_QUERY: &str = include_str!("../../queries/highlights.scm");

// ---- Tests ----

#[cfg(test)]
mod tests {
    use tree_sitter::{Language, Parser, Query};

    fn language() -> Language {
        super::LANGUAGE.into()
    }

    #[test]
    fn the_language_loads_into_a_parser() {
        let mut parser = Parser::new();
        parser.set_language(&language()).unwrap();
        let tree = parser.parse("def x :: i32 = 1", None).unwrap();
        assert!(!tree.root_node().has_error());
    }

    #[test]
    fn the_highlights_query_compiles() {
        let query = Query::new(&language(), super::HIGHLIGHTS_QUERY);
        assert!(query.is_ok(), "{:?}", query.err());
    }
}
