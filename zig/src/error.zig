//! Top-level domain error union (mirrors `src/error.rs`).
pub const AppError = error{
    ConfigError,
    AlpmError,
    AurError,
    NetworkError,
    IoError,
    RegexError,
};
