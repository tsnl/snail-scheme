//! The examples in `examples/` against the front end: each parses with no
//! feedback and no hole, and each loads and scopes with no feedback but
//! for the standard library, which does not exist yet.

use std::fs;
use std::path::{Path, PathBuf};

use resin::feedback::{Kind, Report};
use resin::scope::{Binding, Meaning, Program};
use resin::source::Sources;
use resin::symbol::Symbol;
use resin::{load, parse, print, scope};

const EXAMPLES: &str = "../../examples";

#[test]
fn every_example_parses_with_no_feedback_and_no_hole() {
    let mut examples: Vec<PathBuf> = fs::read_dir(EXAMPLES)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    examples.sort();
    assert!(!examples.is_empty());
    for example in examples {
        let mut sources = Sources::new();
        let mut report = Report::new();
        let source = sources.read(&example).unwrap();
        let module = parse::parse(source, &sources, &mut report);
        assert_eq!(report.render(&sources), "", "{}", example.display());
        let tree = print::print_module(&module);
        assert!(!tree.contains("<hole>"), "{}:\n{tree}", example.display());
    }
}

fn check(entry: &Path, root: &str) -> (Program, Report) {
    let mut sources = Sources::new();
    let mut report = Report::new();
    let loaded = load::load(entry, &[PathBuf::from(root)], &mut sources, &mut report);
    (scope::scope(loaded, &mut report), report)
}

#[test]
fn the_examples_that_need_only_the_prelude_scope_with_no_feedback() {
    for example in ["list", "fibonacci"] {
        let entry = Path::new(EXAMPLES).join(format!("{example}.resin"));
        let (program, report) = check(&entry, "../..");
        assert!(report.entries().is_empty(), "{example}");
        assert_eq!(
            program.entry().name.to_string(),
            format!("examples.{example}")
        );
    }
}

/// The modules each example imports from the standard library.
#[test]
fn the_other_examples_lack_only_the_standard_library() {
    let missing = [
        ("colors", vec!["resin.core.vec", "resin.core.text"]),
        (
            "effects",
            vec!["resin.core.io", "resin.core.string", "resin.core.vec"],
        ),
        ("gpu", vec!["resin.core.vec", "resin.gpu"]),
        ("kernel", vec!["resin.core.vec"]),
    ];
    for (example, modules) in missing {
        let entry = Path::new(EXAMPLES).join(format!("{example}.resin"));
        let (_, report) = check(&entry, "../..");
        let messages: Vec<&str> = report
            .entries()
            .iter()
            .map(|entry| {
                assert_eq!(entry.kind, Kind::Module);
                entry.message.as_str()
            })
            .collect();
        let expected: Vec<String> = modules
            .iter()
            .map(|module| {
                let file = module.replace('.', "/");
                format!("module `{module}` not found: tried `../../{file}.resin`")
            })
            .collect();
        assert_eq!(messages, expected, "{example}");
    }
}

#[test]
fn a_list_and_its_cases_are_in_scope_as_the_list_example_declares_them() {
    let entry = Path::new(EXAMPLES).join("list.resin");
    let (program, _) = check(&entry, "../..");
    let scope = &program.entry().scope;
    let Some(Meaning::One(Binding::Item(list))) = scope.get(Symbol::intern("List")) else {
        panic!("`List` is the module's own enum");
    };
    assert!(matches!(
        program.declaration(*list).kind,
        resin::ast::DeclarationKind::Enum(_)
    ));
    assert!(
        scope.get(Symbol::intern("Cons")).is_none(),
        "a case is not a top-level name"
    );
    let option = scope.get(Symbol::intern("Option"));
    assert!(
        matches!(option, Some(Meaning::One(Binding::Item(_)))),
        "{option:?}"
    );
    let boxed = scope.get(Symbol::intern("box"));
    assert!(
        matches!(boxed, Some(Meaning::One(Binding::Builtin(_)))),
        "{boxed:?}"
    );
}

#[test]
fn operations_of_two_effects_that_share_a_name_are_ambiguous() {
    let entry = Path::new("tests/feedback/ambiguous_operations/main.resin");
    let (program, report) = check(entry, "tests/feedback/ambiguous_operations");
    assert!(report.entries().is_empty());
    let Some(Meaning::Ambiguous(operations)) = program.entry().scope.get(Symbol::intern("raise"))
    else {
        panic!("`raise` names an operation of `Fail` and one of `Exn`");
    };
    assert_eq!(operations.len(), 2);
    assert_ne!(operations[0].effect, operations[1].effect);
}
