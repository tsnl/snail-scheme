//! The front of the Resin compiler: from a program's text to the top level
//! the type checker starts from.
//!
//! Each pass is one module, in the order the program goes through them:
//!
//! 1. `source`: the text of every file, and spans into it.
//! 2. `parse`: one file's text to a tree, then to its `ast`.
//! 3. `load`: the entry file and every module it imports, transitively.
//! 4. `scope`: every top-level declaration as an item, and what each
//!    module's top-level names mean. Its `Program` is the checker's input.
//!
//! `symbol` interns names, `feedback` collects what each pass reports, and
//! `print` dumps an AST as text.

pub mod ast;
pub mod feedback;
pub mod load;
pub mod parse;
pub mod print;
pub mod scope;
pub mod source;
pub mod symbol;
