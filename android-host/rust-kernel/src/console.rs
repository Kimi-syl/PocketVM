//! Guest console: bounded ring buffers bridged to the Android terminal UI.

#[derive(Debug)]
pub struct Console {
    pub output: Vec<u8>,
    pub input: Vec<u8>,
    cap: usize,
}

impl Default for Console {
    fn default() -> Self {
        Self::new(64 * 1024)
    }
}

impl Console {
    pub fn new(cap: usize) -> Self {
        Self {
            output: Vec::new(),
            input: Vec::new(),
            cap,
        }
    }
    pub fn write(&mut self, data: &[u8]) -> usize {
        self.output.extend_from_slice(data);
        if self.output.len() > self.cap {
            let drop = self.output.len() - self.cap;
            self.output.drain(..drop);
        }
        data.len()
    }
    pub fn push_input(&mut self, data: &[u8]) {
        self.input.extend_from_slice(data);
    }
    pub fn input_len(&self) -> usize { self.input.len() }
    pub fn read_input(&mut self, max: usize) -> Vec<u8> {
        let n = max.min(self.input.len());
        self.input.drain(..n).collect()
    }
    pub fn output_str(&self) -> String {
        String::from_utf8_lossy(&self.output).into_owned()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_caps_output() {
        let mut c = Console::new(4);
        c.write(b"hello world");
        assert_eq!(c.output_str(), "orld");
        c.push_input(b"ls\n");
        assert_eq!(c.read_input(2), b"ls");
        assert_eq!(c.read_input(9), b"\n");
    }
}
