//! The `resin` command.
//!
//! - `resin parse FILE` prints the file's AST.
//! - `resin check FILE [--root DIR]...` loads the program that starts at
//!   FILE and builds its top level. Module paths are found under each root
//!   in turn; with none given, the root is the current directory.
//!
//! Both print feedback to standard error, and exit with 1 if there was an
//! error and 2 if the command line was not understood.

use std::path::{Path, PathBuf};
use std::process::ExitCode;

use resin::feedback::{Feedback, Kind, Report};
use resin::source::Sources;
use resin::{load, parse, print, scope};

fn main() -> ExitCode {
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    match arguments.split_first() {
        Some((command, rest)) if command == "parse" => parse_command(rest),
        Some((command, rest)) if command == "check" => check_command(rest),
        _ => usage(),
    }
}

fn parse_command(arguments: &[String]) -> ExitCode {
    let [file] = arguments else {
        return usage();
    };
    let mut sources = Sources::new();
    let mut report = Report::new();
    match sources.read(Path::new(file)) {
        Ok(source) => {
            let module = parse::parse(source, &sources, &mut report);
            print!("{}", print::print_module(&module));
        }
        Err(error) => {
            let message = format!("cannot read `{file}`: {error}");
            report.add(Feedback::error_anywhere(Kind::Module, message));
        }
    }
    finish(&report, &sources)
}

fn check_command(arguments: &[String]) -> ExitCode {
    let Some((file, roots)) = check_arguments(arguments) else {
        return usage();
    };
    let mut sources = Sources::new();
    let mut report = Report::new();
    let loaded = load::load(&file, &roots, &mut sources, &mut report);
    scope::scope(loaded, &mut report);
    finish(&report, &sources)
}

/// `FILE [--root DIR]...`, in any order.
fn check_arguments(arguments: &[String]) -> Option<(PathBuf, Vec<PathBuf>)> {
    let mut file = None;
    let mut roots = Vec::new();
    let mut arguments = arguments.iter();
    while let Some(argument) = arguments.next() {
        match argument.as_str() {
            "--root" => roots.push(PathBuf::from(arguments.next()?)),
            _ if file.is_none() => file = Some(PathBuf::from(argument)),
            _ => return None,
        }
    }
    if roots.is_empty() {
        roots.push(PathBuf::from("."));
    }
    Some((file?, roots))
}

fn finish(report: &Report, sources: &Sources) -> ExitCode {
    eprint!("{}", report.render(sources));
    match report.has_errors() {
        true => ExitCode::from(1),
        false => ExitCode::SUCCESS,
    }
}

fn usage() -> ExitCode {
    eprintln!("usage: resin parse FILE");
    eprintln!("       resin check FILE [--root DIR]...");
    ExitCode::from(2)
}
