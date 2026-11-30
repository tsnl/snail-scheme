//! Buffered byte streams for `snail-scheme`'s ports: files, standard input,
//! output and error. Text is bytes that are UTF-8, which `snail-scheme`
//! encodes and decodes. The owning file registry closes them explicitly;
//! the borrowed standard streams remain open after invocation cleanup.

use std::{
    cell::RefCell,
    fs::File,
    io::{BufReader, BufWriter, Read, Write},
};

// ---- Ports ----

pub(crate) enum Port {
    Input(BufReader<Box<dyn Read>>),
    FileOutput(BufWriter<File>),
    Stdout,
    Stderr,
    Closed,
    #[cfg(test)]
    Capture(Vec<u8>),
}

impl Port {
    pub(crate) fn input_file(path: &str) -> Result<Self, String> {
        let file = File::open(path).map_err(|e| format!("{path}: {e}"))?;
        Ok(Self::Input(BufReader::new(Box::new(file))))
    }

    pub(crate) fn stdin() -> Self {
        Self::Input(BufReader::new(Box::new(std::io::stdin())))
    }

    pub(crate) fn output_file(path: &str) -> Result<Self, String> {
        File::create(path)
            .map(|file| Self::FileOutput(BufWriter::new(file)))
            .map_err(|e| format!("{path}: {e}"))
    }

    pub(crate) fn is_output(&self) -> bool {
        match self {
            Self::FileOutput(_) | Self::Stdout | Self::Stderr => true,
            #[cfg(test)]
            Self::Capture(_) => true,
            _ => false,
        }
    }

    pub(crate) fn close(&mut self) -> Result<(), String> {
        if self.is_output() {
            self.flush()?;
        }
        *self = Self::Closed;
        Ok(())
    }

    /// The bytes available next, at most `maximum` and at least one, or
    /// none at the end of the input. Bytes already buffered are answered
    /// without waiting for more.
    pub(crate) fn read_some(&mut self, maximum: usize) -> Result<Vec<u8>, String> {
        let input = match self {
            Self::Input(input) => input,
            Self::Closed => return Err("port is closed".into()),
            _ => return Err("expected an input port".into()),
        };
        let mut bytes = vec![0_u8; maximum.max(1)];
        loop {
            match input.read(&mut bytes) {
                Ok(count) => {
                    bytes.truncate(count);
                    return Ok(bytes);
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e.to_string()),
            }
        }
    }

    pub(crate) fn flush(&mut self) -> Result<(), String> {
        match self {
            Self::FileOutput(file) => file.flush().map_err(|error| error.to_string()),
            Self::Stdout => flush_standard_output(),
            Self::Stderr => Ok(()),
            #[cfg(test)]
            Self::Capture(_) => Ok(()),
            _ => Err("expected an open output port".into()),
        }
    }

    pub(crate) fn write_bytes(&mut self, bytes: &[u8]) -> Result<(), String> {
        match self {
            Self::FileOutput(file) => file.write_all(bytes).map_err(|e| e.to_string()),
            Self::Stdout => write_standard_output(bytes),
            Self::Stderr => {
                write_patiently(&mut std::io::stderr().lock(), bytes).map_err(|e| e.to_string())
            }
            #[cfg(test)]
            Self::Capture(buffer) => {
                buffer.extend_from_slice(bytes);
                Ok(())
            }
            Self::Closed => Err("port is closed".into()),
            _ => Err("expected an output port".into()),
        }
    }
}

// ---- Standard output ----

// Standard output is line buffered. A newline, a full buffer, a standard-input
// read, an explicit flush or cleanup writes it. Taking the buffer before the
// write reports a failure once; the text that failed to write is discarded.
thread_local! {
    static STANDARD_OUTPUT: RefCell<Vec<u8>> = const { RefCell::new(Vec::new()) };
}

const STANDARD_OUTPUT_CAPACITY: usize = 8192;

fn write_standard_output(bytes: &[u8]) -> Result<(), String> {
    let full = STANDARD_OUTPUT.with_borrow_mut(|buffer| {
        buffer.extend_from_slice(bytes);
        bytes.contains(&b'\n') || buffer.len() >= STANDARD_OUTPUT_CAPACITY
    });
    if full {
        flush_standard_output()
    } else {
        Ok(())
    }
}

pub(crate) fn flush_standard_output() -> Result<(), String> {
    let bytes = STANDARD_OUTPUT.with_borrow_mut(std::mem::take);
    if bytes.is_empty() {
        return Ok(());
    }
    let mut output = std::io::stdout().lock();
    write_patiently(&mut output, &bytes).map_err(|e| e.to_string())
}

// A host may hand over standard output as a non-blocking pipe, which
// refuses writes while it is full, as when a program prints faster than
// its reader reads. Waiting a moment and writing the rest keeps the output
// whole; other failures end the program.
fn write_patiently(output: &mut impl Write, mut bytes: &[u8]) -> std::io::Result<()> {
    let wait = || std::thread::sleep(std::time::Duration::from_millis(1));
    while !bytes.is_empty() {
        match output.write(bytes) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(count) => bytes = &bytes[count..],
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => wait(),
            Err(e) => return Err(e),
        }
    }
    loop {
        match output.flush() {
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => wait(),
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => {}
            result => return result,
        }
    }
}

// ---- Tests ----

#[cfg(test)]
impl Port {
    pub(crate) fn input_bytes(bytes: &[u8]) -> Self {
        Self::Input(BufReader::new(Box::new(std::io::Cursor::new(
            bytes.to_vec(),
        ))))
    }

    pub(crate) fn output_bytes() -> Self {
        Self::Capture(Vec::new())
    }

    pub(crate) fn captured(&self) -> Result<&[u8], String> {
        match self {
            Self::Capture(bytes) => Ok(bytes),
            _ => Err("expected captured output".into()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_what_is_there_and_then_the_end() {
        let mut port = Port::input_bytes("aλ😀".as_bytes());
        assert_eq!(port.read_some(2).unwrap(), b"a\xce");
        assert_eq!(
            port.read_some(64).unwrap(),
            vec![0xbb, 0xf0, 0x9f, 0x98, 0x80]
        );
        assert_eq!(port.read_some(64).unwrap(), Vec::<u8>::new());
    }

    // Refuses every other write, as a full non-blocking pipe does.
    struct Busy {
        written: Vec<u8>,
        ready: bool,
    }

    impl Write for Busy {
        fn write(&mut self, bytes: &[u8]) -> std::io::Result<usize> {
            self.ready = !self.ready;
            if !self.ready {
                return Err(std::io::ErrorKind::WouldBlock.into());
            }
            let count = bytes.len().min(3);
            self.written.extend_from_slice(&bytes[..count]);
            Ok(count)
        }

        fn flush(&mut self) -> std::io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn writes_whole_output_to_a_busy_pipe() {
        let mut pipe = Busy {
            written: Vec::new(),
            ready: false,
        };
        write_patiently(&mut pipe, b"a long line of output").unwrap();
        assert_eq!(pipe.written, b"a long line of output");
    }

    #[test]
    fn reads_bytes_that_are_not_text() {
        let mut port = Port::input_bytes(&[0x89, b'P', 0xff]);
        assert_eq!(port.read_some(64).unwrap(), [0x89, b'P', 0xff]);
        assert_eq!(port.read_some(64).unwrap(), Vec::<u8>::new());
        port.close().unwrap();
        assert!(port.read_some(64).is_err());
    }

    #[test]
    fn writes_bytes_that_are_not_text() {
        let path = std::env::temp_dir().join(format!("snail-write-bytes-{}", std::process::id()));
        let mut port = Port::output_file(path.to_str().unwrap()).unwrap();
        port.write_bytes(&[0x89, b'P', 0xff]).unwrap();
        port.close().unwrap();
        assert!(port.write_bytes(&[0]).is_err());
        assert_eq!(std::fs::read(&path).unwrap(), [0x89, b'P', 0xff]);
        std::fs::remove_file(path).unwrap();
    }
}
