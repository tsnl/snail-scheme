//! The module graph.
//!
//! In: the entry file, and the roots under which module paths name files:
//! `examples.list` is `ROOT/examples/list.resin`. Out: `Loaded`, every
//! module the entry needs, each parsed once, with each module after the
//! modules it imports. The prelude comes first and the entry last.
//!
//! A module is found under the first root that has it. One that cannot be
//! found, a cycle of imports, and a generated module (`NAME.gen.resin`,
//! which nothing builds yet) are reported at the import that asks for them,
//! once for each module.

use std::collections::HashSet;
use std::fmt;
use std::path::{Path, PathBuf};

use crate::ast;
use crate::feedback::{Feedback, Kind, Report};
use crate::parse::parse;
use crate::source::{SourceId, Sources, Span};
use crate::symbol::Symbol;

/// The prelude's own source. `Option` and `Result` are written in Resin;
/// everything else in the prelude is built in (`scope::Builtin`).
pub const PRELUDE: &str = include_str!("prelude.resin");

// ---- Modules and their names ----

/// A module's path, `resin.core.vec`, which is also its name.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ModuleName(pub Vec<Symbol>);

impl ModuleName {
    /// The prelude's name, under which an import can also find it.
    pub fn prelude() -> ModuleName {
        ModuleName(vec![Symbol::intern("resin"), Symbol::intern("prelude")])
    }

    pub fn of_path(path: &ast::ModulePath) -> ModuleName {
        ModuleName(path.segments.iter().map(|segment| segment.symbol).collect())
    }

    /// `examples/list.resin`, relative to a root, as `examples.list`.
    fn of_file(relative: &Path) -> ModuleName {
        let mut segments: Vec<String> = relative
            .iter()
            .map(|part| part.to_string_lossy().into_owned())
            .collect();
        if let Some(last) = segments.last_mut() {
            *last = last.trim_end_matches(".resin").to_string();
        }
        ModuleName(
            segments
                .iter()
                .map(|segment| Symbol::intern(segment))
                .collect(),
        )
    }

    /// `ROOT/resin/core/vec`, to which `.resin` or `.gen.resin` is added.
    fn under(&self, root: &Path) -> PathBuf {
        let relative: PathBuf = self.0.iter().map(|segment| segment.text()).collect();
        match root == Path::new(".") {
            true => relative,
            false => root.join(relative),
        }
    }
}

impl fmt::Display for ModuleName {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let segments: Vec<&str> = self.0.iter().map(|segment| segment.text()).collect();
        f.write_str(&segments.join("."))
    }
}

/// One parsed module.
pub struct LoadedModule {
    pub name: ModuleName,
    pub source: SourceId,
    pub ast: ast::Module,
}

/// Every module the entry needs, each after the modules it imports: the
/// prelude first, the entry last. If the entry could not be read, only the
/// prelude.
pub struct Loaded {
    pub modules: Vec<LoadedModule>,
}

// ---- Loading ----

pub fn load(entry: &Path, roots: &[PathBuf], sources: &mut Sources, report: &mut Report) -> Loaded {
    let mut loader = Loader {
        roots,
        sources,
        report,
        modules: Vec::new(),
        asked: HashSet::new(),
        chain: Vec::new(),
    };
    let prelude = loader.sources.add("<prelude>", PRELUDE);
    loader.visit(ModuleName::prelude(), prelude);
    match loader.sources.read(entry) {
        Ok(source) => loader.visit(entry_name(entry, roots), source),
        Err(error) => {
            let message = format!("cannot read `{}`: {error}", entry.display());
            loader
                .report
                .add(Feedback::error_anywhere(Kind::Module, message));
        }
    }
    Loaded {
        modules: loader.modules,
    }
}

struct Loader<'a> {
    roots: &'a [PathBuf],
    sources: &'a mut Sources,
    report: &'a mut Report,
    modules: Vec<LoadedModule>,
    /// Every module asked for so far, found or not, so that each is parsed
    /// once and each failure is reported once.
    asked: HashSet<ModuleName>,
    /// The modules being loaded, each imported by the one before it.
    chain: Vec<ModuleName>,
}

/// Where a module path leads under the roots.
enum Found {
    File(PathBuf),
    Generator(PathBuf),
    /// Nothing: these are the files that were tried.
    Nothing(Vec<PathBuf>),
}

impl Loader<'_> {
    /// Parse a module, load what it imports, then add it after them.
    fn visit(&mut self, name: ModuleName, source: SourceId) {
        self.asked.insert(name.clone());
        self.chain.push(name.clone());
        let ast = parse(source, self.sources, self.report);
        for import in ast.import.iter().flat_map(|import| &import.imports) {
            self.follow(import);
        }
        self.chain.pop();
        self.modules.push(LoadedModule { name, source, ast });
    }

    fn follow(&mut self, import: &ast::Import) {
        let segments = &import.path.segments;
        if segments.is_empty() || segments.iter().any(|name| name.symbol.text().is_empty()) {
            return; // The path did not parse, and that was reported.
        }
        let name = ModuleName::of_path(&import.path);
        let span = import.path.span;
        if self.chain.contains(&name) {
            return self.report_cycle(&name, span);
        }
        if !self.asked.insert(name.clone()) {
            return;
        }
        match self.find(&name) {
            Found::File(path) => match self.sources.read(&path) {
                Ok(source) => self.visit(name, source),
                Err(error) => {
                    let message = format!("cannot read `{}`: {error}", path.display());
                    self.report
                        .add(Feedback::error(Kind::Module, span, message));
                }
            },
            Found::Generator(path) => {
                let message = format!(
                    "`{name}` is generated by `{}`, and generated modules are not built yet",
                    path.display()
                );
                self.report
                    .add(Feedback::error(Kind::Module, span, message));
            }
            Found::Nothing(tried) => self.report_not_found(&name, span, &tried),
        }
    }

    fn find(&self, name: &ModuleName) -> Found {
        let mut tried = Vec::new();
        for root in self.roots {
            let base = name.under(root);
            let file = base.with_extension("resin");
            let generator = base.with_extension("gen.resin");
            if file.is_file() {
                return Found::File(file);
            }
            if generator.is_file() {
                return Found::Generator(generator);
            }
            tried.push(file);
        }
        Found::Nothing(tried)
    }

    fn report_not_found(&mut self, name: &ModuleName, span: Span, tried: &[PathBuf]) {
        let tried: Vec<String> = tried
            .iter()
            .map(|path| format!("`{}`", path.display()))
            .collect();
        let message = format!("module `{name}` not found: tried {}", tried.join(", "));
        self.report
            .add(Feedback::error(Kind::Module, span, message));
    }

    /// `a` imports `b`, which imports `a`: the chain from the module's
    /// first appearance back to itself.
    fn report_cycle(&mut self, name: &ModuleName, span: Span) {
        let start = self.chain.iter().position(|link| link == name).unwrap_or(0);
        let mut links = self.chain[start..].iter().chain([name]);
        let mut message = format!("import cycle: `{}`", links.next().unwrap());
        for (index, link) in links.enumerate() {
            let verb = if index == 0 {
                " imports"
            } else {
                ", which imports"
            };
            message.push_str(&format!("{verb} `{link}`"));
        }
        self.report
            .add(Feedback::error(Kind::Module, span, message));
    }
}

/// The entry's module path is its path relative to the root that holds
/// it. Outside every root, it is the file's own name.
fn entry_name(entry: &Path, roots: &[PathBuf]) -> ModuleName {
    let absolute = entry.canonicalize().unwrap_or_else(|_| entry.to_path_buf());
    for root in roots {
        let Ok(root) = root.canonicalize() else {
            continue;
        };
        if let Ok(relative) = absolute.strip_prefix(&root) {
            return ModuleName::of_file(relative);
        }
    }
    ModuleName::of_file(Path::new(entry.file_name().unwrap_or_default()))
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_module_name_is_its_path_under_the_root() {
        let name = ModuleName::of_file(Path::new("examples/list.resin"));
        assert_eq!(name.to_string(), "examples.list");
        let file = name.under(Path::new(".")).with_extension("resin");
        assert_eq!(file, Path::new("examples/list.resin"));
        let generator = name.under(Path::new("lib")).with_extension("gen.resin");
        assert_eq!(generator, Path::new("lib/examples/list.gen.resin"));
    }
}
