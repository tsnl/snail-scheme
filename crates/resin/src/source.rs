//! The program's text.
//!
//! In: files read from disk, and the prelude's text. Out: a `SourceId` for
//! each, and `Span`s that later passes attach to everything they build. A
//! span is three numbers, so it is `Copy` and costs nothing to keep; the
//! text it points into stays here, in `Sources`, for as long as the
//! compiler runs.

use std::io;
use std::path::{Path, PathBuf};

// ---- Sources ----

/// One file in `Sources`, by its place in the order the files were added.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub struct SourceId(u32);

/// The text of one file, and where each of its lines starts.
pub struct Source {
    path: PathBuf,
    text: String,
    /// The byte offset of the first character of each line. The first
    /// entry is 0, so there is always at least one line.
    line_starts: Vec<u32>,
}

/// Every file the compiler has read.
#[derive(Default)]
pub struct Sources {
    files: Vec<Source>,
}

impl Sources {
    pub fn new() -> Self {
        Self::default()
    }

    /// Keep `text` as the file at `path`. The path is shown as given.
    pub fn add(&mut self, path: impl Into<PathBuf>, text: impl Into<String>) -> SourceId {
        let text = text.into();
        assert!(u32::try_from(text.len()).is_ok(), "a source is under 4 GiB");
        let line_starts = line_starts(&text);
        let id = SourceId(self.files.len() as u32);
        self.files.push(Source {
            path: path.into(),
            text,
            line_starts,
        });
        id
    }

    /// Read the file at `path` and keep it.
    pub fn read(&mut self, path: &Path) -> io::Result<SourceId> {
        let text = std::fs::read_to_string(path)?;
        Ok(self.add(path, text))
    }

    pub fn get(&self, id: SourceId) -> &Source {
        &self.files[id.0 as usize]
    }
}

fn line_starts(text: &str) -> Vec<u32> {
    let after_newlines = text.match_indices('\n').map(|(at, _)| at as u32 + 1);
    std::iter::once(0).chain(after_newlines).collect()
}

// ---- Lines and columns ----

/// A place in a file as a person counts it: lines and columns start at 1,
/// and a column counts Unicode scalar values, so a tab is one column.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Location {
    pub line: u32,
    pub column: u32,
}

impl Source {
    pub fn path(&self) -> &Path {
        &self.path
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    /// The line and column of the byte at `offset`.
    pub fn location(&self, offset: u32) -> Location {
        let line = self.line_starts.partition_point(|&start| start <= offset) - 1;
        let start = self.line_starts[line] as usize;
        let column = self.text[start..offset as usize].chars().count();
        Location {
            line: line as u32 + 1,
            column: column as u32 + 1,
        }
    }

    /// The text of line `line` (1-based), without its line break.
    pub fn line(&self, line: u32) -> &str {
        let index = line as usize - 1;
        let start = self.line_starts[index] as usize;
        let end = match self.line_starts.get(index + 1) {
            Some(&next) => next as usize,
            None => self.text.len(),
        };
        self.text[start..end].trim_end_matches(['\n', '\r'])
    }
}

// ---- Spans ----

/// The bytes `start..end` of one file.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Span {
    pub source: SourceId,
    pub start: u32,
    pub end: u32,
}

impl Span {
    pub fn new(source: SourceId, start: u32, end: u32) -> Self {
        debug_assert!(start <= end);
        Self { source, start, end }
    }

    /// The empty span just after this one, where something is missing.
    pub fn after(self) -> Span {
        Span::new(self.source, self.end, self.end)
    }

    /// From the start of this span to the end of `last`, in the same file.
    pub fn to(self, last: Span) -> Span {
        Span::new(self.source, self.start, last.end.max(self.start))
    }
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locations_count_lines_and_scalar_values_from_one() {
        let mut sources = Sources::new();
        let id = sources.add("a.resin", "ab\n\tμx\n");
        let source = sources.get(id);
        assert_eq!(source.location(0), Location { line: 1, column: 1 });
        assert_eq!(source.location(3), Location { line: 2, column: 1 });
        // The tab is one column and `μ` is one, though it is two bytes.
        assert_eq!(source.location(6), Location { line: 2, column: 3 });
        assert_eq!(source.location(8), Location { line: 3, column: 1 });
    }

    #[test]
    fn a_line_is_read_without_its_break() {
        let mut sources = Sources::new();
        let id = sources.add("a.resin", "one\r\ntwo");
        assert_eq!(sources.get(id).line(1), "one");
        assert_eq!(sources.get(id).line(2), "two");
    }
}
