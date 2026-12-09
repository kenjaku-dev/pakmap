//! v0.10.1 phase 5 — `y` yank (OSC 52): copies a package name to the
//! terminal clipboard through the xterm OSC 52 standard
//! (`\x1b]52;c;<base64>\x07`), written via the crossterm queue — no clipboard
//! crate (SSH-surviving by design), with a compact standard-alphabet base64
//! encoder for the payload.

/// Standard-alphabet base64 (A–Z a–z 0–9 + /, `=` pad) — byte-groups with
/// a 2/1 leftover tail, exactly the encoder the OSC 52 body needs.
fn base64_encode(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).map_or(0, |&v| v as u32);
        let b2 = chunk.get(2).map_or(0, |&v| v as u32);
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[(n >> 18) as usize & 0x3f] as char);
        out.push(TABLE[(n >> 12) as usize & 0x3f] as char);
        if chunk.len() > 1 {
            out.push(TABLE[(n >> 6) as usize & 0x3f] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[n as usize & 0x3f] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// The pure yank envelope: ESC ] 52 ; c ; base64(UTF-8 bytes) BEL.
pub(super) fn osc52_copy_seq(name: &str) -> String {
    format!("\x1b]52;c;{}\x07", base64_encode(name.as_bytes()))
}

/// The write site: queue (not execute — the frame owns the flush rhythm)
/// the sequence onto stdout and flush once; unsupported terminals eat it
/// silently (the plan's nondetectable refusal — the flash + README line
/// carry the honesty).
pub(super) fn queue_osc52(seq: &str) {
    use std::io::Write as _;
    let mut out = std::io::stdout();
    let _ = crossterm::queue!(out, crossterm::style::Print(seq));
    let _ = out.flush();
}
