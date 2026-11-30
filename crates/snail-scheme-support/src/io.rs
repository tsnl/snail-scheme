//! Paths, staged text, arguments and the environment for `(snail core io)`.
//! Files and the standard streams are the host's, which a program reads
//! and writes as a task waits (host/native/streams.mjs).

use crate::fail_message;
use std::{cell::RefCell, path::Path};

// WASI has no working directory of its own; the host passes it as SNAIL_CWD
// and relative paths are resolved against it.
const WORKING_DIRECTORY: &str = "SNAIL_CWD";

pub(crate) fn resolved(path: String) -> String {
    match std::env::var(WORKING_DIRECTORY) {
        Ok(directory) if !path.starts_with('/') => format!("{directory}/{path}"),
        _ => path,
    }
}

pub(crate) fn staged_path(count: u32) -> Result<String, String> {
    staged_text(count).map(resolved)
}

// ---- Filesystem operations ----

// The compiler stages a final String argument immediately before the call.
// Each operation copies it to an owned path before touching the filesystem;
// no pathname construction or transfer state survives the call.
#[unsafe(export_name = "snail:io/file-exists")]
pub extern "C" fn file_exists(count: u32) -> i32 {
    checked(staged_path(count).and_then(|path| {
        Path::new(&path)
            .try_exists()
            .map(i32::from)
            .map_err(|error| format!("{path}: {error}"))
    }))
}

// ---- Staged text ----

// Rust cannot read `snail-scheme`'s managed strings, so a call that takes text is
// preceded by `stage`: `snail-scheme` copies the text's UTF-8 to the address it
// returns, and the call receives its count of bytes. `stage` reserves four
// bytes a slot, so Bytes, staged after a length, fit too. The address is
// valid until the next `stage`, and `snail-scheme` stages just before the call
// that reads it. The buffer only grows, so zeroing it costs no more than the
// longest text.
thread_local! {
    static STAGED: RefCell<Vec<u32>> = const { RefCell::new(Vec::new()) };
}

#[unsafe(export_name = "snail:io/stage")]
pub extern "C" fn stage(count: u32) -> u32 {
    STAGED.with_borrow_mut(|staged| {
        if staged.len() < count as usize {
            staged.resize(count as usize, 0);
        }
        staged.as_mut_ptr() as u32
    })
}

pub(crate) fn staged_text(count: u32) -> Result<String, String> {
    STAGED.with_borrow(|staged| {
        let slots = staged
            .get(..(count as usize).div_ceil(4))
            .ok_or("more text than was staged")?;
        let mut bytes: Vec<u8> = slots.iter().flat_map(|slot| slot.to_le_bytes()).collect();
        bytes.truncate(count as usize);
        String::from_utf8(bytes).map_err(|_| "staged text is not UTF-8".to_string())
    })
}

// ---- Command-line arguments ----

// The arguments never change during an invocation, so `snail-scheme` reads them as
// total functions: a count, then each argument's UTF-8 one byte at a time.
// The environment's reads below hand their texts over the same way.
fn byte_count(text: &str) -> i32 {
    i32::try_from(text.len()).unwrap_or(i32::MAX)
}

fn byte_at(text: &str, position: i32) -> Result<u32, String> {
    usize::try_from(position)
        .ok()
        .and_then(|position| text.as_bytes().get(position))
        .map(|&byte| u32::from(byte))
        .ok_or_else(|| format!("no byte {position} in {text:?}"))
}

fn argument(index: i32) -> Result<String, String> {
    usize::try_from(index)
        .ok()
        .and_then(|index| std::env::args().nth(index))
        .ok_or_else(|| format!("no command-line argument {index}"))
}

#[unsafe(export_name = "snail:process/argument-count")]
pub extern "C" fn argument_count() -> i32 {
    i32::try_from(std::env::args().count()).unwrap_or(i32::MAX)
}

#[unsafe(export_name = "snail:process/argument-length")]
pub extern "C" fn argument_length(index: i32) -> i32 {
    checked(argument(index).map(|text| byte_count(&text)))
}

#[unsafe(export_name = "snail:process/argument-byte")]
pub extern "C" fn argument_byte(index: i32, position: i32) -> u32 {
    checked(argument(index).and_then(|text| byte_at(&text, position)))
}

// ---- Environment ----

// The environment never changes during an invocation either, so `snail-scheme`
// reads a variable as a total function, staging its name for each read: its
// length, or -1 when it is unset or not Unicode, then each byte. SNAIL_CWD
// is the host's channel for the working directory, not the program's
// environment, so it reads as unset; `working-directory` reads it instead.
fn variable(name: &str) -> Option<String> {
    if name == WORKING_DIRECTORY {
        None
    } else {
        std::env::var(name).ok()
    }
}

#[unsafe(export_name = "snail:process/variable-length")]
pub extern "C" fn variable_length(count: u32) -> i32 {
    let name = checked(staged_text(count));
    variable(&name).map_or(-1, |value| byte_count(&value))
}

#[unsafe(export_name = "snail:process/variable-byte")]
pub extern "C" fn variable_byte(position: i32, count: u32) -> u32 {
    let name = checked(staged_text(count));
    let value = variable(&name).ok_or_else(|| format!("{name} is not set"));
    checked(value.and_then(|value| byte_at(&value, position)))
}

// The directory relative paths resolve against, or -1 on a host that
// passes none, as a page's does.
#[unsafe(export_name = "snail:process/directory-length")]
pub extern "C" fn directory_length() -> i32 {
    std::env::var(WORKING_DIRECTORY).map_or(-1, |directory| byte_count(&directory))
}

#[unsafe(export_name = "snail:process/directory-byte")]
pub extern "C" fn directory_byte(position: i32) -> u32 {
    let directory = std::env::var(WORKING_DIRECTORY).map_err(|_| "no working directory".into());
    checked(directory.and_then(|directory| byte_at(&directory, position)))
}

pub(crate) fn checked<T>(result: Result<T, String>) -> T {
    result.unwrap_or_else(|error| fail_message(&error))
}

// ---- Tests ----

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn staged_text_is_copied_and_checks_its_utf8() {
        // "λ😀", six bytes, little-endian in two slots.
        STAGED.with_borrow_mut(|staged| *staged = vec![0x9ff0_bbce, 0x0000_8098]);
        let path = staged_text(6).unwrap();
        assert_eq!(path, "λ😀");
        assert!(staged_text(9).is_err());
        assert!(staged_text(3).is_err());
        // ED A0 begins a surrogate, which UTF-8 never encodes.
        STAGED.with_borrow_mut(|staged| *staged = vec![0x0080_a0ed]);
        assert!(staged_text(3).is_err());
        assert_eq!(staged_text(0).unwrap(), "");
        assert_eq!(path, "λ😀");
    }
}
