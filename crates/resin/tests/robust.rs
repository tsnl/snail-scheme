//! The parser on damaged text. It never fails: whatever it is given, it
//! gives back a module, and a hole in that module was reported.
//!
//! The damage is taken from the examples: each cut short at every third
//! byte, each with one line removed, and each with one byte replaced by a
//! character no rule expects there.

use std::fs;
use std::path::PathBuf;

use resin::feedback::Report;
use resin::source::Sources;
use resin::{parse, print};

fn examples() -> Vec<String> {
    let mut paths: Vec<PathBuf> = fs::read_dir("../../examples")
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .collect();
    paths.sort();
    paths
        .iter()
        .map(|path| fs::read_to_string(path).unwrap())
        .collect()
}

/// Parses `text`, renders what was reported, and checks that a hole never
/// comes without feedback.
fn parse_damaged(text: &str) {
    let mut sources = Sources::new();
    let mut report = Report::new();
    let source = sources.add("damaged.resin", text);
    let module = parse::parse(source, &sources, &mut report);
    let rendered = report.render(&sources);
    let tree = print::print_module(&module);
    assert!(
        !tree.contains("<hole>") || !rendered.is_empty(),
        "a hole with no feedback in:\n{text}"
    );
}

#[test]
fn every_example_cut_short_still_parses() {
    for text in examples() {
        let cuts = (0..text.len()).step_by(3);
        for cut in cuts.filter(|&cut| text.is_char_boundary(cut)) {
            parse_damaged(&text[..cut]);
        }
    }
}

#[test]
fn every_example_with_a_line_removed_still_parses() {
    for text in examples() {
        let lines: Vec<&str> = text.lines().collect();
        for removed in 0..lines.len() {
            let mut kept = lines.clone();
            kept.remove(removed);
            parse_damaged(&kept.join("\n"));
        }
    }
}

#[test]
fn every_example_with_a_stray_character_still_parses() {
    for text in examples() {
        for stray in [")", "}", "|", "=", "\"", "'", "@"] {
            let places = (0..text.len()).step_by(11);
            for place in places.filter(|&place| text.is_char_boundary(place)) {
                let damaged = format!("{}{stray}{}", &text[..place], &text[place..]);
                parse_damaged(&damaged);
            }
        }
    }
}
