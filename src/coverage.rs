//! Coverage measurement (`cargo llvm-cov`) of processes that replace themselves with `exec`.
//!
//! The instrumentation writes its counters when the process exits. `claude-profile run`,
//! `start` and `desktop --exec` never exit – they become Claude – so their counters would be
//! lost. `flush` writes them right before the `exec`. Outside coverage builds it does nothing.

#[cfg(coverage)]
extern "C" {
    fn __llvm_profile_write_file() -> i32;
}

pub fn flush() {
    #[cfg(coverage)]
    // SAFETY: provided by the LLVM profiler runtime that coverage builds link; takes no
    // arguments and only writes the counters of this process to its profile file.
    unsafe {
        __llvm_profile_write_file();
    }
}
