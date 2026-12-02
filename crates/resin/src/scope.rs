//! The top level, made ready for the checker.
//!
//! In: `Loaded`, the parsed modules, each after the modules it imports.
//! Out: the `Program`, which is the type checker's input:
//!
//! - every declaration of every module as an item, numbered by `ItemId`
//!   (an `impl` too, though it has no name);
//! - for each module, its `Scope`: what each top-level name means there;
//! - for each module, its exports, checked.
//!
//! This is not name resolution. Local names are bound by `let`, `match`,
//! parameters and the like, and the checker resolves them in its own
//! context, falling back on the module's scope for the rest.
//!
//! A module's top-level names are, in order of strength:
//!
//! 1. its own declarations, and as names of their own, each operation of
//!    its effects and each function of its traits, since both are called
//!    as plain functions. An enum's cases are not: `List.Cons` is found
//!    through `List`. Nor are a trait's associated types: `Self.Item`;
//! 2. the names it imports;
//! 3. the prelude, which the first two shadow.
//!
//! A name may come from one of these only once, but for one case (README,
//! section 4): operations of different effects may share a name. Then the
//! bare name is ambiguous in that module, the scope keeps every candidate,
//! and the checker asks for the effect to be written, `Exn.raise`.

use std::collections::HashMap;

use crate::ast::{self, DeclarationKind, ExprKind, Name, TraitMember};
use crate::feedback::{Feedback, Kind, Report};
use crate::load::{Loaded, ModuleName};
use crate::source::{SourceId, Span};
use crate::symbol::Symbol;

// ---- The program ----

/// A module, by its place in `Program::modules`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ModuleId(pub u32);

/// A declaration, by its place in `Program::items`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ItemId(pub u32);

/// The whole program as the checker receives it.
pub struct Program {
    /// Each module after the modules it imports: the prelude first, the
    /// entry last.
    pub modules: Vec<Module>,
    /// Every declaration of every module, module by module, in order.
    pub items: Vec<Item>,
}

pub struct Module {
    pub name: ModuleName,
    pub source: SourceId,
    pub ast: ast::Module,
    pub scope: Scope,
    /// What importers may take, in the order the `export` lists it.
    pub exports: Vec<Export>,
}

/// A declaration: the module it is in, and its place in that module's
/// `ast.declarations`.
#[derive(Clone, Copy, Debug)]
pub struct Item {
    pub module: ModuleId,
    pub declaration: usize,
}

impl Program {
    pub fn module(&self, id: ModuleId) -> &Module {
        &self.modules[id.0 as usize]
    }

    pub fn declaration(&self, item: ItemId) -> &ast::Declaration {
        let item = self.items[item.0 as usize];
        &self.module(item.module).ast.declarations[item.declaration]
    }

    /// The module the program was started from; the prelude, if the entry
    /// could not be read.
    pub fn entry(&self) -> &Module {
        self.modules.last().expect("the prelude is always loaded")
    }
}

// ---- What a name means ----

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Binding {
    /// A declaration: a definition, a struct, an enum, an effect, a trait
    /// or an extern.
    Item(ItemId),
    Operation(Operation),
    Member(Member),
    Builtin(Builtin),
}

/// An effect's operation, by its place in the effect's `operations`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Operation {
    pub effect: ItemId,
    pub index: usize,
}

/// A trait's function, by its place in the trait's `members`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Member {
    pub trait_: ItemId,
    pub index: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Meaning {
    One(Binding),
    /// Operations of two or more effects that share this name. Each effect
    /// is here once.
    Ambiguous(Vec<Operation>),
}

/// What each top-level name of one module means.
#[derive(Default)]
pub struct Scope {
    names: HashMap<Symbol, Meaning>,
}

impl Scope {
    pub fn get(&self, name: Symbol) -> Option<&Meaning> {
        self.names.get(&name)
    }
}

/// A name a module exports, and what it means. An ambiguous name is
/// exported once for each of its operations.
#[derive(Clone, Copy, Debug)]
pub struct Export {
    pub name: Name,
    pub binding: Binding,
}

// ---- Builtins ----

/// The prelude's names that are built into the compiler. `Self` is not
/// one: the checker binds it in traits and impls. Nor are `Return` and
/// `Continue`, marks the checker reads where a clause's row is written,
/// nor `continue`, `state` and `state_ref`, which it binds in a clause.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Builtin {
    I8,
    I16,
    I32,
    I64,
    U8,
    U16,
    U32,
    U64,
    Usize,
    F16,
    F32,
    F64,
    Bool,
    Char,
    ToI8,
    ToI16,
    ToI32,
    ToI64,
    ToU8,
    ToU16,
    ToU32,
    ToU64,
    ToUsize,
    ToF16,
    ToF32,
    ToF64,
    ToChar,
    Type,
    Effect,
    Never,
    IO,
    Array,
    Box,
    /// `box`
    MakeBox,
    Unbox,
    /// The type `Ref(T)`. A reference itself is made by `&x`.
    Ref,
    Clone,
    /// `drop`
    DropValue,
    /// The two traits that every type has exactly one of.
    Copy,
    Drop,
    String,
    Str,
}

impl Builtin {
    pub const ALL: [Builtin; 42] = {
        use Builtin::*;
        [
            I8, I16, I32, I64, U8, U16, U32, U64, Usize, F16, F32, F64, Bool, Char, ToI8, ToI16,
            ToI32, ToI64, ToU8, ToU16, ToU32, ToU64, ToUsize, ToF16, ToF32, ToF64, ToChar, Type,
            Effect, Never, IO, Array, Box, MakeBox, Unbox, Ref, Clone, DropValue, Copy, Drop,
            String, Str,
        ]
    };

    pub fn name(self) -> &'static str {
        use Builtin::*;
        match self {
            I8 => "i8",
            I16 => "i16",
            I32 => "i32",
            I64 => "i64",
            U8 => "u8",
            U16 => "u16",
            U32 => "u32",
            U64 => "u64",
            Usize => "usize",
            F16 => "f16",
            F32 => "f32",
            F64 => "f64",
            Bool => "bool",
            Char => "char",
            ToI8 => "to_i8",
            ToI16 => "to_i16",
            ToI32 => "to_i32",
            ToI64 => "to_i64",
            ToU8 => "to_u8",
            ToU16 => "to_u16",
            ToU32 => "to_u32",
            ToU64 => "to_u64",
            ToUsize => "to_usize",
            ToF16 => "to_f16",
            ToF32 => "to_f32",
            ToF64 => "to_f64",
            ToChar => "to_char",
            Type => "Type",
            Effect => "Effect",
            Never => "Never",
            IO => "IO",
            Array => "Array",
            Box => "Box",
            MakeBox => "box",
            Unbox => "unbox",
            Ref => "Ref",
            Clone => "clone",
            DropValue => "drop",
            Copy => "Copy",
            Drop => "Drop",
            String => "String",
            Str => "Str",
        }
    }
}

// ---- Building the program ----

/// Each module's scope is built after those of the modules it imports, so
/// their exports are known when its imports are read.
pub fn scope(loaded: Loaded, report: &mut Report) -> Program {
    let mut program = Program {
        modules: Vec::new(),
        items: Vec::new(),
    };
    let mut by_name: HashMap<ModuleName, ModuleId> = HashMap::new();
    for loaded in loaded.modules {
        let id = ModuleId(program.modules.len() as u32);
        let declared = declared_names(&loaded.ast, program.items.len());
        let count = loaded.ast.declarations.len();
        let items = (0..count).map(|declaration| Item {
            module: id,
            declaration,
        });
        program.items.extend(items);
        let mut builder = Builder::new(report);
        builder.declare_all(declared);
        let exports = builder.exports(&loaded.ast);
        for import in loaded.ast.import.iter().flat_map(|import| &import.imports) {
            builder.import(import, &program, &by_name);
        }
        builder.add_prelude(program.modules.first());
        by_name.insert(loaded.name.clone(), id);
        program.modules.push(Module {
            name: loaded.name,
            source: loaded.source,
            ast: loaded.ast,
            scope: Scope {
                names: builder.names,
            },
            exports,
        });
    }
    program
}

/// Every name a module's declarations give it, in order, with what each
/// means. `first_item` is the `ItemId` of the module's first declaration.
fn declared_names(module: &ast::Module, first_item: usize) -> Vec<(Name, Binding)> {
    let mut names = Vec::new();
    for (index, declaration) in module.declarations.iter().enumerate() {
        let item = ItemId((first_item + index) as u32);
        let name = match &declaration.kind {
            DeclarationKind::Definition(definition) => definition.name,
            DeclarationKind::Struct(declaration) => declaration.name,
            DeclarationKind::Enum(declaration) => declaration.name,
            DeclarationKind::Extern(declaration) => declaration.name,
            DeclarationKind::Effect(effect) => {
                let operations = effect.operations.iter().enumerate();
                let operations = operations.map(|(index, operation)| {
                    let binding = Binding::Operation(Operation {
                        effect: item,
                        index,
                    });
                    (operation.name, binding)
                });
                names.extend(operations);
                effect.name
            }
            DeclarationKind::Trait(trait_) => {
                let members = trait_.members.iter().enumerate();
                let functions = members.filter_map(|(index, member)| match member {
                    TraitMember::Function(function) if !gives_a_type(function) => {
                        let member = Member {
                            trait_: item,
                            index,
                        };
                        Some((function.name, Binding::Member(member)))
                    }
                    _ => None,
                });
                names.extend(functions);
                trait_.name
            }
            DeclarationKind::Impl(_) => continue,
        };
        names.push((name, Binding::Item(item)));
    }
    names.retain(|(name, _)| !name.symbol.text().is_empty());
    names
}

/// `fun Mapped(B: Type) -> Type` declares a type, as `Item: Type` does.
/// Both are reached through the type they belong to, `Self.Item`, and are
/// not names of their own.
fn gives_a_type(function: &ast::FunctionDeclaration) -> bool {
    matches!(&function.header.result.kind, ExprKind::Name(name) if name.text() == "Type")
}

// ---- Building one scope ----

/// Where a name was first bound, for the notes of a collision.
#[derive(Clone)]
enum Origin {
    Declared,
    Imported(ModuleName),
}

struct Builder<'r> {
    names: HashMap<Symbol, Meaning>,
    origins: HashMap<Symbol, (Span, Origin)>,
    report: &'r mut Report,
}

impl<'r> Builder<'r> {
    fn new(report: &'r mut Report) -> Self {
        Self {
            names: HashMap::new(),
            origins: HashMap::new(),
            report,
        }
    }

    fn declare_all(&mut self, declared: Vec<(Name, Binding)>) {
        for (name, binding) in declared {
            if matches!(binding, Binding::Operation(_)) && name.symbol.text() == "drop" {
                let message =
                    "no operation may be named `drop`, the name of a handler's last clause";
                self.report
                    .add(Feedback::error(Kind::Scope, name.span, message));
                continue;
            }
            self.bind(name, binding, Origin::Declared);
        }
    }

    /// Bind `name`, unless it is bound already to something else; then it
    /// is an error, but for operations of different effects.
    fn bind(&mut self, name: Name, binding: Binding, origin: Origin) {
        let Some(meaning) = self.names.get_mut(&name.symbol) else {
            self.names.insert(name.symbol, Meaning::One(binding));
            self.origins.insert(name.symbol, (name.span, origin));
            return;
        };
        if !merge(meaning, binding) {
            self.report_collision(name, origin);
        }
    }

    fn report_collision(&mut self, name: Name, origin: Origin) {
        let (first, first_origin) = self.origins[&name.symbol].clone();
        let (message, note) = match (first_origin, origin) {
            (Origin::Declared, Origin::Declared) => (
                format!("`{}` is declared twice", name.symbol),
                "the first declaration is here",
            ),
            (Origin::Declared, Origin::Imported(module)) => (
                format!(
                    "`{}` is imported from `{module}`, and this module declares it too",
                    name.symbol
                ),
                "the declaration is here",
            ),
            (Origin::Imported(first), Origin::Imported(module)) => (
                format!(
                    "`{}` is imported from both `{first}` and `{module}`",
                    name.symbol
                ),
                "the first import is here",
            ),
            (Origin::Imported(module), Origin::Declared) => (
                format!(
                    "`{}` is declared, and imported from `{module}` too",
                    name.symbol
                ),
                "the import is here",
            ),
        };
        let feedback = Feedback::error(Kind::Scope, name.span, message).note(first, note);
        self.report.add(feedback);
    }

    /// The module's `export` list, each name checked to be one the module
    /// declares. Called before any import is bound, so every name in scope
    /// is a declaration.
    fn exports(&mut self, module: &ast::Module) -> Vec<Export> {
        let names = module.export.iter().flat_map(|export| &export.names);
        let mut exports = Vec::new();
        for &name in names.filter(|name| !name.symbol.text().is_empty()) {
            match self.names.get(&name.symbol) {
                Some(Meaning::One(binding)) => exports.push(Export {
                    name,
                    binding: *binding,
                }),
                Some(Meaning::Ambiguous(operations)) => {
                    let each = operations.iter().map(|&operation| Export {
                        name,
                        binding: Binding::Operation(operation),
                    });
                    exports.extend(each);
                }
                None => {
                    let message = format!(
                        "`{}` is not declared in this module, so it cannot be exported",
                        name.symbol
                    );
                    self.report
                        .add(Feedback::error(Kind::Scope, name.span, message));
                }
            }
        }
        exports
    }

    /// Bind what `import` takes from a module loaded earlier. A module that
    /// was not loaded was reported by `load`, and gives nothing.
    fn import(
        &mut self,
        import: &ast::Import,
        program: &Program,
        by_name: &HashMap<ModuleName, ModuleId>,
    ) {
        let module_name = ModuleName::of_path(&import.path);
        let Some(&id) = by_name.get(&module_name) else {
            return;
        };
        let exports = &program.module(id).exports;
        let Some(names) = &import.names else {
            for export in exports {
                let symbol = export.name.symbol;
                let name = Name {
                    symbol,
                    span: import.path.span,
                };
                self.bind(name, export.binding, Origin::Imported(module_name.clone()));
            }
            return;
        };
        for &name in names {
            self.import_name(name, &module_name, exports);
        }
    }

    /// Bind `name` to what `module` exports under it: one thing, or each
    /// operation of an ambiguous name.
    fn import_name(&mut self, name: Name, module: &ModuleName, exports: &[Export]) {
        let mut found = false;
        for export in exports
            .iter()
            .filter(|export| export.name.symbol == name.symbol)
        {
            found = true;
            self.bind(name, export.binding, Origin::Imported(module.clone()));
        }
        if !found && !name.symbol.text().is_empty() {
            let message = format!("`{module}` does not export `{}`", name.symbol);
            self.report
                .add(Feedback::error(Kind::Scope, name.span, message));
        }
    }

    /// The builtins, then the prelude module's exports, each where the
    /// module has not bound the name itself. `prelude` is `None` while the
    /// prelude module is itself being built.
    fn add_prelude(&mut self, prelude: Option<&Module>) {
        for builtin in Builtin::ALL {
            let name = Symbol::intern(builtin.name());
            self.names
                .entry(name)
                .or_insert(Meaning::One(Binding::Builtin(builtin)));
        }
        for export in prelude.iter().flat_map(|prelude| &prelude.exports) {
            let meaning = Meaning::One(export.binding);
            self.names.entry(export.name.symbol).or_insert(meaning);
        }
    }
}

/// Add `binding` to a name that already means something, if the two can
/// share it, and say whether they could. The same thing twice is shared.
/// So is a second operation of one effect, or member of one trait, with
/// the name of the first: the parser reported that.
fn merge(meaning: &mut Meaning, binding: Binding) -> bool {
    if let Binding::Operation(new) = binding {
        match meaning {
            Meaning::One(Binding::Operation(old)) if old.effect != new.effect => {
                let old = *old;
                *meaning = Meaning::Ambiguous(vec![old, new]);
                return true;
            }
            Meaning::Ambiguous(operations) => {
                if !operations
                    .iter()
                    .any(|operation| operation.effect == new.effect)
                {
                    operations.push(new);
                }
                return true;
            }
            _ => {}
        }
    }
    match (meaning, binding) {
        (Meaning::One(Binding::Operation(old)), Binding::Operation(new)) => {
            old.effect == new.effect
        }
        (Meaning::One(Binding::Member(old)), Binding::Member(new)) => old.trait_ == new.trait_,
        (Meaning::One(old), new) => *old == new,
        (Meaning::Ambiguous(_), _) => false,
    }
}
