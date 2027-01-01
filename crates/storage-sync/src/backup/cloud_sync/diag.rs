//! In-memory, thread-local reason for the failure of ONE exchange step on the
//! calling worker thread. The bridge's blocking wrapper drains it right after
//! the step returns, so nothing outlives the thread or the operation.
//!
//! Only fixed enum-like words, counts and short digests of opaque unit ids are
//! recorded: never a host name, address, user name, credential, command, URL,
//! ETag, header value or record body. Global unit ids are static record names
//! and are reported verbatim; host and group ids are random opaque ids and are
//! reported as the first 8 hex digits of their SHA-256.
use super::super::GLOBALS;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::cell::RefCell;

/// How the local form of a unit that is not byte-identical to the
/// acknowledged ledger relates to it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum UnitState {
    /// Present locally, absent from the ledger.
    LocalOnly,
    /// Present in the ledger, absent locally (a deletion once it is stamped).
    LedgerOnly,
    /// Present on both sides with different content.
    Different,
}

/// One diverged unit: a fixed category plus a non-identifying reference.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct DivergedUnit {
    pub kind: &'static str,
    pub unit: String,
    pub state: UnitState,
}

/// The structured reason of one failed step. Every field is optional: a step
/// fills in only what it knows.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
pub struct Notes {
    /// Fixed reason word of the failing check (`capture.unstamped`, ...).
    pub reason: Option<&'static str>,
    /// Diverged units, at most [`MAX_LISTED`] of them, in id order.
    pub diverged: Vec<DivergedUnit>,
    /// Diverged units in total (the list above may be truncated).
    pub diverged_total: usize,
    /// Diverged units by category (count per kind, never truncated).
    pub diverged_by_kind: Vec<(&'static str, usize)>,
    /// This device holds an acknowledged ledger (false: unpublished baseline).
    pub ledger: Option<bool>,
    /// No stored ETag: this device never completed an exchange with the target.
    pub first_contact: Option<bool>,
    /// Units of the acknowledged ledger.
    pub ledger_items: Option<usize>,
    /// Pending stamps in the device-local mutation journal (`None`: no journal).
    pub journal_pending: Option<usize>,
    /// A named inner error (variant name only, never its payload).
    pub inner: Option<&'static str>,
    /// The stored cloud object as it was read, before any decryption: its
    /// size in bytes and what its first bytes look like (`hspsyn01`, `empty`,
    /// `truncated`, `html`, `json`, `text`, `other`). Tells a damaged or
    /// replaced object from a wrong password; never an address, ETag or
    /// content.
    pub object_bytes: Option<usize>,
    pub object_kind: Option<&'static str>,
}

/// At most this many diverged units are listed; the counts stay exact.
pub const MAX_LISTED: usize = 12;

/// What the first bytes of a stored object look like. Only fixed words: the
/// HSPTerm magic (whole, or truncated below one sealed block), nothing at
/// all, an HTML page (a server's error page stored in place of the object),
/// JSON, other text, or anything else. Independent of the failure reason:
/// a short JSON body is `json` with `envelope.short`.
pub fn object_kind(bytes: &[u8]) -> &'static str {
    const MAGIC: &[u8; 8] = b"HSPSYN01";
    if bytes.is_empty() {
        return "empty";
    }
    if bytes.starts_with(MAGIC) {
        // Shorter than one sealed block: a truncated HSPTerm object.
        return if bytes.len() < 76 + 16 {
            "truncated"
        } else {
            "hspsyn01"
        };
    }
    let head: Vec<u8> = bytes
        .iter()
        .take(64)
        .map(|b| b.to_ascii_lowercase())
        .collect();
    let head: &[u8] = &head;
    let trimmed: &[u8] = {
        let mut start = 0;
        while start < head.len() && (head[start] as char).is_whitespace() {
            start += 1;
        }
        &head[start..]
    };
    if trimmed.starts_with(b"<!doctype")
        || trimmed.starts_with(b"<html")
        || trimmed.starts_with(b"<?xml")
    {
        return "html";
    }
    if trimmed.starts_with(b"{") || trimmed.starts_with(b"[") {
        return "json";
    }
    if bytes
        .iter()
        .take(256)
        .all(|b| *b == 0x09 || *b == 0x0a || *b == 0x0d || (0x20..0x7f).contains(b))
    {
        return "text";
    }
    "other"
}

/// Record the stored object as read (size and byte-shape class) on the
/// current note, for the failure detail of the decrypt that follows.
pub fn object(bytes: &[u8]) {
    let (len, kind) = (bytes.len(), object_kind(bytes));
    set(|notes| {
        notes.object_bytes = Some(len);
        notes.object_kind = Some(kind);
    });
}

thread_local! {
    static NOTES: RefCell<Option<Notes>> = const { RefCell::new(None) };
}

/// Discard whatever an earlier step left on this thread.
pub fn reset() {
    NOTES.with(|slot| *slot.borrow_mut() = None);
}

/// Add to the current note. A later call for the same field replaces it: the
/// most specific check that ran last wins.
pub fn set(edit: impl FnOnce(&mut Notes)) {
    NOTES.with(|slot| edit(slot.borrow_mut().get_or_insert_with(Notes::default)));
}

/// The note of the step that just finished on this thread, and clear it.
pub fn take() -> Notes {
    NOTES.with(|slot| slot.borrow_mut().take().unwrap_or_default())
}

/// Fixed, non-identifying category of a sync unit id.
pub fn unit_kind(id: &str) -> &'static str {
    if crate::repository::valid_id(id, "host") {
        "host"
    } else if id.starts_with("group-") {
        if id == "group-default" {
            "group_default"
        } else {
            "group"
        }
    } else if id == "catalog-order" {
        "order"
    } else if id == super::super::HISTORY {
        "history"
    } else if id == "sftp-bookmarks-v1" {
        "bookmarks"
    } else if id == crate::quick_commands::RECORD {
        "quick_commands"
    } else if id == crate::terminal_preferences::RECORD {
        "preferences"
    } else if id == crate::appearance::RECORD {
        "appearance"
    } else if id == crate::sftp_view_settings::RECORD {
        "sftp_view"
    } else if GLOBALS.contains(&id) {
        "global"
    } else {
        "other"
    }
}

/// Non-identifying reference of a unit id. Global preference units carry a
/// static record name and are reported as such; opaque host/group ids are
/// reduced to a short digest so a log can correlate units without listing
/// anything a user could tie to a server.
pub fn unit_ref(id: &str) -> String {
    match unit_kind(id) {
        "host" => format!("h:{}", digest(id)),
        "group" => format!("g:{}", digest(id)),
        "other" => format!("u:{}", digest(id)),
        _ => id.to_owned(),
    }
}

fn digest(id: &str) -> String {
    Sha256::digest(id.as_bytes())
        .iter()
        .take(4)
        .map(|b| format!("{b:02x}"))
        .collect()
}

/// Record a divergence list (truncated to [`MAX_LISTED`]) with exact counts.
pub fn diverged(units: &[(String, UnitState)]) {
    set(|notes| {
        let mut by_kind: Vec<(&'static str, usize)> = Vec::new();
        for (id, _) in units {
            let kind = unit_kind(id);
            match by_kind.iter_mut().find(|(k, _)| *k == kind) {
                Some((_, count)) => *count += 1,
                None => by_kind.push((kind, 1)),
            }
        }
        notes.diverged = units
            .iter()
            .take(MAX_LISTED)
            .map(|(id, state)| DivergedUnit {
                kind: unit_kind(id),
                unit: unit_ref(id),
                state: *state,
            })
            .collect();
        notes.diverged_total = units.len();
        notes.diverged_by_kind = by_kind;
    });
}
