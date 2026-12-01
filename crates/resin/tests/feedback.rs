//! Feedback fixtures, in the manner of a corpus. Each `feedback/NAME.resin`
//! is checked as a program whose root is `feedback/`, and each directory
//! `feedback/NAME/` as one that starts at its `main.resin` with the
//! directory as its root. What is reported must be, character for
//! character, `feedback/NAME.expected`. With `RESIN_BLESS=1` in the
//! environment, the expected files are written instead.

use std::fs;
use std::path::{Path, PathBuf};

use resin::feedback::Report;
use resin::source::Sources;
use resin::{load, scope};

const FIXTURES: &str = "tests/feedback";

#[test]
fn every_fixture_reports_what_it_expects() {
    let bless = std::env::var_os("RESIN_BLESS").is_some();
    let mut failures = Vec::new();
    for (name, entry, root) in fixtures() {
        let expected_path = Path::new(FIXTURES).join(format!("{name}.expected"));
        let actual = check(&entry, &root);
        if bless {
            fs::write(&expected_path, &actual).unwrap();
            continue;
        }
        let expected = fs::read_to_string(&expected_path).unwrap_or_default();
        if actual != expected {
            failures.push(format!(
                "---- {name}: expected\n{expected}---- but got\n{actual}"
            ));
        }
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}

/// Each fixture's name, entry file and root, in order of name.
fn fixtures() -> Vec<(String, PathBuf, PathBuf)> {
    let mut paths: Vec<PathBuf> = fs::read_dir(FIXTURES)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    paths.sort();
    let fixture = |path: PathBuf| {
        let name = path.file_stem()?.to_string_lossy().into_owned();
        if path.is_dir() {
            return Some((name, path.join("main.resin"), path));
        }
        let is_resin = path
            .extension()
            .is_some_and(|extension| extension == "resin");
        is_resin.then(|| (name, path, PathBuf::from(FIXTURES)))
    };
    paths.into_iter().filter_map(fixture).collect()
}

fn check(entry: &Path, root: &Path) -> String {
    let mut sources = Sources::new();
    let mut report = Report::new();
    let loaded = load::load(entry, &[root.to_path_buf()], &mut sources, &mut report);
    scope::scope(loaded, &mut report);
    report.render(&sources)
}
