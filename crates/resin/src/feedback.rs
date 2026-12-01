//! What the compiler tells the user.
//!
//! In: the problems each pass finds. Out: text for a terminal. A pass
//! records a `Feedback` in the `Report` it is handed and goes on, so one
//! run tells of every problem it can find rather than the first. Rendering
//! is deterministic, so tests compare it as text.
//!
//! A message is a plain sentence with no full stop at its end. It names
//! things of the program in backticks and says what was expected.

use std::fmt::{self, Write};

use crate::source::{Location, Sources, Span};

// ---- Feedback ----

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Severity {
    Error,
    Warning,
}

/// Which pass found the problem, and so what kind of rule it breaks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// The text does not follow the grammar, or a rule the parser checks.
    Syntax,
    /// A module cannot be found or loaded.
    Module,
    /// A top-level name is declared, imported or exported wrongly.
    Scope,
}

/// Something more about a problem, at a place of its own.
#[derive(Clone, Debug)]
pub struct Note {
    pub message: String,
    pub span: Span,
}

#[derive(Clone, Debug)]
pub struct Feedback {
    pub severity: Severity,
    pub kind: Kind,
    pub message: String,
    /// Where the problem is. Only a problem with no place in any file,
    /// such as an entry file that cannot be read, has none.
    pub span: Option<Span>,
    pub notes: Vec<Note>,
}

impl Feedback {
    pub fn error(kind: Kind, span: Span, message: impl Into<String>) -> Self {
        Self {
            severity: Severity::Error,
            kind,
            message: message.into(),
            span: Some(span),
            notes: Vec::new(),
        }
    }

    pub fn error_anywhere(kind: Kind, message: impl Into<String>) -> Self {
        Self {
            severity: Severity::Error,
            kind,
            message: message.into(),
            span: None,
            notes: Vec::new(),
        }
    }

    pub fn note(mut self, span: Span, message: impl Into<String>) -> Self {
        let message = message.into();
        self.notes.push(Note { message, span });
        self
    }
}

impl fmt::Display for Kind {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Kind::Syntax => "syntax",
            Kind::Module => "module",
            Kind::Scope => "scope",
        })
    }
}

impl fmt::Display for Severity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Severity::Error => "error",
            Severity::Warning => "warning",
        })
    }
}

// ---- Report ----

/// The feedback of one run, in the order the passes found it.
#[derive(Default)]
pub struct Report {
    entries: Vec<Feedback>,
}

impl Report {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn add(&mut self, feedback: Feedback) {
        self.entries.push(feedback);
    }

    pub fn entries(&self) -> &[Feedback] {
        &self.entries
    }

    pub fn has_errors(&self) -> bool {
        self.entries
            .iter()
            .any(|entry| entry.severity == Severity::Error)
    }

    /// Every entry as text, ordered by file and then by place in the file,
    /// as a reader goes through them. Entries with no place come first.
    pub fn render(&self, sources: &Sources) -> String {
        let mut entries: Vec<&Feedback> = self.entries.iter().collect();
        entries.sort_by_key(|entry| entry.span.map(|span| (span.source, span.start)));
        let mut out = String::new();
        for entry in entries {
            render_feedback(&mut out, entry, sources);
        }
        out
    }
}

// ---- Rendering ----

/// `path:line:column: kind error: message`, the line it is on with the
/// span underlined, then each note the same way, indented.
fn render_feedback(out: &mut String, feedback: &Feedback, sources: &Sources) {
    let what = format!(
        "{} {}: {}",
        feedback.kind, feedback.severity, feedback.message
    );
    match feedback.span {
        Some(span) => render_place(out, "", span, &what, sources),
        None => writeln!(out, "{what}").unwrap(),
    }
    for note in &feedback.notes {
        let what = format!("note: {}", note.message);
        render_place(out, "  ", note.span, &what, sources);
    }
}

fn render_place(out: &mut String, indent: &str, span: Span, what: &str, sources: &Sources) {
    let source = sources.get(span.source);
    let start = source.location(span.start);
    let path = source.path().display();
    writeln!(
        out,
        "{indent}{path}:{}:{}: {what}",
        start.line, start.column
    )
    .unwrap();
    let text = source.line(start.line);
    let number = start.line.to_string();
    let gutter = " ".repeat(number.len());
    let underline = underline(text, start.column, source.location(span.end), start.line);
    writeln!(out, "{}", format!("{indent}{number} | {text}").trim_end()).unwrap();
    writeln!(out, "{indent}{gutter} | {underline}").unwrap();
}

/// Spaces up to the span, keeping tabs so the carets line up under any tab
/// width, then a caret for each column of the span on this line, at least
/// one. A span that goes on to later lines is underlined to this line's end.
fn underline(text: &str, column: u32, end: Location, line: u32) -> String {
    let before = text.chars().take(column as usize - 1);
    let pad: String = before.map(|c| if c == '\t' { '\t' } else { ' ' }).collect();
    let line_length = text.chars().count() as u32 + 1;
    let end_column = if end.line == line {
        end.column
    } else {
        line_length
    };
    let carets = end_column.saturating_sub(column).max(1);
    format!("{pad}{}", "^".repeat(carets as usize))
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_error_shows_its_line_and_its_notes() {
        let mut sources = Sources::new();
        let id = sources.add("a.resin", "def f() -> i32 = 1\ndef f() -> i32 = 2\n");
        let mut report = Report::new();
        report.add(
            Feedback::error(Kind::Scope, Span::new(id, 23, 24), "`f` is declared twice")
                .note(Span::new(id, 4, 5), "the first is here"),
        );
        let expected = "\
a.resin:2:5: scope error: `f` is declared twice
2 | def f() -> i32 = 2
  |     ^
  a.resin:1:5: note: the first is here
  1 | def f() -> i32 = 1
    |     ^
";
        assert_eq!(report.render(&sources), expected);
        assert!(report.has_errors());
    }

    #[test]
    fn carets_follow_tabs_and_stop_at_the_end_of_the_line() {
        let mut sources = Sources::new();
        let id = sources.add("t.resin", "\tlet x\n  = 1");
        let mut report = Report::new();
        report.add(Feedback::error(
            Kind::Syntax,
            Span::new(id, 1, 9),
            "spans lines",
        ));
        let rendered = report.render(&sources);
        assert!(rendered.ends_with("  | \t^^^^^\n"), "{rendered}");
    }
}
