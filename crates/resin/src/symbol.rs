//! Interned names.
//!
//! In: the text of a name. Out: a `Symbol`, a number that is equal for
//! equal text, so names compare and hash as integers. The interner is one
//! table for the whole process, and its strings are leaked: a compiler run
//! never forgets a name it has seen.
//!
//! The number a name gets depends on the order of interning, which differs
//! between runs that intern from several threads. So nothing that is
//! printed may be ordered by symbol; order by text instead.

use std::collections::HashMap;
use std::fmt;
use std::sync::{LazyLock, Mutex};

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct Symbol(u32);

#[derive(Default)]
struct Interner {
    symbols: HashMap<&'static str, Symbol>,
    texts: Vec<&'static str>,
}

static INTERNER: LazyLock<Mutex<Interner>> = LazyLock::new(Default::default);

impl Symbol {
    pub fn intern(text: &str) -> Symbol {
        let mut interner = INTERNER.lock().unwrap();
        if let Some(&symbol) = interner.symbols.get(text) {
            return symbol;
        }
        let text: &'static str = Box::leak(text.into());
        let symbol = Symbol(interner.texts.len() as u32);
        interner.texts.push(text);
        interner.symbols.insert(text, symbol);
        symbol
    }

    pub fn text(self) -> &'static str {
        INTERNER.lock().unwrap().texts[self.0 as usize]
    }
}

impl fmt::Display for Symbol {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.text())
    }
}

impl fmt::Debug for Symbol {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "`{}`", self.text())
    }
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn equal_text_is_one_symbol() {
        let first = Symbol::intern("fibonacci");
        assert_eq!(first, Symbol::intern("fibonacci"));
        assert_ne!(first, Symbol::intern("fast_fibonacci"));
        assert_eq!(first.text(), "fibonacci");
        assert_eq!(first.to_string(), "fibonacci");
    }
}
