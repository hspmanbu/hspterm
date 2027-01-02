//! Bounded GET/conditional-PUT exchange, driven by an explicit operation or a
//! future configuration-change scheduler. This module never starts a request.
use super::*;

/// Only a successful provider read constructs these. Network/TLS/permission
/// errors must return an error, never Missing. Present carries the validator
/// of the stored content: the server's strong ETag, or — when the server sent
/// none — the digest of the very bytes returned here.
pub enum RemoteRead {
    Missing,
    Present {
        etag: EntityTag,
        ciphertext: Vec<u8>,
    },
}
pub struct Exchange {
    pub(super) operation: u128,
    pub(super) local: Document,
    pub(super) original: Document,
    /// Last locally applied baseline: the shared three-way merge ancestor.
    pub(super) base: Document,
    pub(super) remote: Option<Document>,
    pub(super) remote_prior: Option<Document>,
    local_choice: Option<Document>,
    /// Host entries the last read folded into another cloud identity (same
    /// endpoint): local ID -> surviving cloud ID. The apply needs them to keep
    /// the folded entries' history and bookmarks mapped after their removal.
    pub(super) folds: BTreeMap<String, String>,
    pub(super) etag: Option<EntityTag>,
    reads: u8,
    readdress: bool,
    pub(super) resolution: Divergence,
    pub(super) actor: String,
}
pub enum ExchangeStep {
    Upload(PendingUpload),
    AlreadyCurrent(Acknowledged),
    References(PendingReferences),
}
pub struct PendingReferences {
    pub(super) remote: Document,
    pub(super) etag: EntityTag,
    pub(super) summary: MergeSummary,
}
impl ExchangeStep {
    pub fn summary(&self) -> MergeSummary {
        match self {
            Self::Upload(p) => p.summary(),
            Self::AlreadyCurrent(a) => a.summary(),
            Self::References(p) => p.summary.clone(),
        }
    }
    pub fn uploads(&self) -> bool {
        matches!(self, Self::Upload(_))
    }
}
pub struct PendingUpload {
    operation: u128,
    document: Document,
    ciphertext: Vec<u8>,
    condition: PublicationCondition,
    summary: MergeSummary,
    folds: BTreeMap<String, String>,
    /// Set by [`Exchange::accept_replace`]: the cloud object this replaces
    /// could not be opened, so this publication REPLACES its content with
    /// this device's configuration instead of merging into it.
    replace: bool,
}
/// Acknowledgment capability, not a serializable payload or diagnostic record.
/// The driver must create it ONLY after a publication whose final path
/// reported exactly the published length and carried a validator (the strong
/// ETag of the HEAD after the MOVE, or of a direct PUT's answer, or a
/// read-back GET whose bytes matched), or a verified GET whose plaintext
/// already equals the merge.
pub struct Acknowledged {
    pub(super) operation: u128,
    pub(super) document: Document,
    pub(super) etag: EntityTag,
    summary: MergeSummary,
    pub(super) folds: BTreeMap<String, String>,
}
impl Acknowledged {
    pub fn snapshots(&self) -> Vec<SnapshotInfo> {
        self.document.snapshots()
    }
    pub fn summary(&self) -> MergeSummary {
        self.summary.clone()
    }
}
impl Exchange {
    pub fn new(proposal: &LocalProposal, base: &Document) -> Self {
        Self {
            operation: proposal.operation,
            local: proposal.document.clone(),
            original: proposal.document.clone(),
            base: base.clone(),
            remote: None,
            remote_prior: None,
            local_choice: None,
            folds: BTreeMap::new(),
            etag: None,
            reads: 0,
            readdress: false,
            resolution: Divergence::Unresolved,
            actor: proposal.actor.clone(),
        }
    }
    /// A 412 retries from a fresh GET, with the ORIGINAL frozen local changes.
    /// Three attempts bound one operation. A conflict never changes an ETag,
    /// writes local data, creates a new change stamp or starts another request.
    ///
    /// `adopt_legacy`: a first-contact object that fails decryption under the
    /// expected collection but succeeds under its own header collection (same
    /// password, pre-derivation identifier) is either ADOPTED — re-keyed to
    /// this device's collection so the next conditional publication migrates
    /// the dataset in place — or reported as [`SyncError::LegacyCollection`]
    /// when this device cannot prove it ever synchronized that identifier.
    pub fn accept_read(
        &mut self,
        read: RemoteRead,
        password: &[u8],
        now: u64,
        adopt_legacy: bool,
    ) -> Result<ExchangeStep> {
        if self.reads >= 3 {
            // Another device kept publishing between this exchange's verified
            // reads and its conditional PUTs. The LOCAL source never changed —
            // reporting `Changed` here made every subsequent status panel and
            // run log blame the local source, and (since source_changed is
            // deliberately not auto-retried) left one device permanently
            // failing while its faster peer always won the If-Match race.
            return Err(SyncError::RemoteMoved);
        }
        self.reads += 1;
        match read {
            RemoteRead::Missing => {
                let document = self.local.clone();
                let ciphertext = document.encrypt(password, now)?;
                Ok(ExchangeStep::Upload(PendingUpload {
                    operation: self.operation,
                    document,
                    ciphertext,
                    condition: PublicationCondition::CreateOnly,
                    summary: MergeSummary::default(),
                    folds: BTreeMap::new(),
                    replace: false,
                }))
            }
            RemoteRead::Present { etag, ciphertext } => {
                // What was read, before any decryption: size and byte-shape
                // class, for the failure detail when the decrypt below fails.
                diag::object(&ciphertext);
                // `Some` only for a well-formed OTHER collection in the header
                // (a readable identifier this device does not expect); an
                // HTML page, garbage or a truncated object is `None`.
                let foreign = Document::header_collection(&ciphertext)
                    .filter(|c| *c != self.local.collection());
                self.readdress = foreign.is_some();
                let mut remote =
                    match Document::decrypt(&ciphertext, password, self.local.collection(), now) {
                        Ok(remote) => remote,
                        Err(SyncError::Invalid) => {
                            // Same password under a legacy identifier? AEAD success
                            // with the header as AAD is the proof; a failure keeps
                            // the plain wrong-password outcome. Only `Invalid`
                            // takes this path: `NewerDataset` means the object
                            // already decrypted under the expected identifier and
                            // holds a unit this version cannot read, so no second
                            // key derivation or legacy adoption applies to it.
                            let legacy = Document::decrypt_legacy(&ciphertext, password, now)
                                .map_err(|error| {
                                    if foreign.is_some() && matches!(error, SyncError::Invalid) {
                                        // The object is addressed to ANOTHER collection
                                        // and this password does not open it either:
                                        // a different dataset's password at this
                                        // address, not a corrupt form of ours.
                                        diag::set(|notes| {
                                            notes.reason = Some("envelope.legacy_aead")
                                        });
                                    }
                                    error
                                })?;
                            if !adopt_legacy {
                                return Err(SyncError::LegacyCollection);
                            }
                            legacy.rekey(self.local.collection())?
                        }
                        Err(error) => return Err(error),
                    };
                // First contact with an existing dataset (EMPTY baseline) on a
                // device without user content of its own: the fresh-install
                // case. Its default group, order and preference units are
                // what any new installation writes before synchronizing, not
                // edits of a dataset it has never seen, so a three-way merge
                // against an empty ancestor would wrongly report every
                // overlapping unit as "modified on both sides". The cloud
                // document is adopted as a whole instead; only command
                // history keeps its union. Nothing is published unless that
                // union adds entries.
                if self.base.items.is_empty() && self.local.pristine()? {
                    self.local = self.local.adopted(&remote, &self.actor, now)?;
                    self.base = remote.clone();
                }
                (self.remote_prior, self.local_choice, self.folds) =
                    self.local.align_hosts(&mut self.base, &mut remote)?;
                self.remote = Some(remote.clone());
                self.etag = Some(etag);
                let etag = self.etag.clone().expect("etag stored before rebuild");
                self.rebuild(&remote, &etag, password, now)
            }
        }
    }
    /// Verified remote reads of this exchange so far (diagnostic only). The
    /// third read reports a remote race.
    pub fn reads(&self) -> u8 {
        self.reads
    }
    /// The explicit recovery for a stored object this device cannot open:
    /// publish THIS device's configuration over it. The caller offers it only
    /// after the ordinary read of the same object failed with `Invalid` and
    /// the user, warned that the cloud's current content is replaced by this
    /// device, asked for it; other devices read the new object under the
    /// shared derivation afterwards and merge their pending changes against
    /// it like any other cloud change.
    ///
    /// The very same bytes are read first: an object that DOES open takes the
    /// ordinary exchange (nothing is replaced), a legacy identifier keeps its
    /// adoption path (`LegacyCollection`) and a newer dataset keeps its
    /// upgrade (`NewerDataset`) — only the envelope failures (another
    /// dataset's password or derivation at this address, an empty, truncated
    /// or replaced object) are replaced. The publication is guarded by the
    /// validator of the bytes that were read (`If-Match` on the MOVE that
    /// replaces the object, the content comparison otherwise), so an object
    /// another device is writing concurrently is never overwritten blindly;
    /// it is staged beside the object first, so the damaged object is never
    /// made worse by a broken upload. Nothing of the unreadable content is
    /// retained.
    pub fn accept_replace(
        &mut self,
        read: RemoteRead,
        password: &[u8],
        now: u64,
    ) -> Result<ExchangeStep> {
        let RemoteRead::Present { etag, ciphertext } = read else {
            return self.accept_read(read, password, now, false);
        };
        match self.accept_read(
            RemoteRead::Present {
                etag: etag.clone(),
                ciphertext,
            },
            password,
            now,
            false,
        ) {
            Ok(step) => Ok(step),
            Err(SyncError::Invalid) => {
                let document = self.local.clone();
                let ciphertext = document.encrypt(password, now)?;
                diag::set(|notes| notes.reason = Some("replace.unreadable_object"));
                Ok(ExchangeStep::Upload(PendingUpload {
                    operation: self.operation,
                    document,
                    ciphertext,
                    condition: PublicationCondition::Match(etag),
                    summary: MergeSummary::default(),
                    folds: BTreeMap::new(),
                    replace: true,
                }))
            }
            Err(error) => Err(error),
        }
    }
    /// Host entries the last read folded into another cloud identity with the
    /// same endpoint (diagnostic only).
    pub fn folds(&self) -> usize {
        self.folds.len()
    }
    /// Recompute the merge and its review step from the frozen local proposal,
    /// the applied baseline and the last verified remote read, applying any
    /// explicit whole-direction choice. An unresolved both-modified unit keeps
    /// the local side tentatively and is never published (the driver refuses
    /// to confirm such a step); reference repair is only offered once no
    /// unresolved divergence remains, so the direction dialog always comes
    /// first and never re-appears behind a repaired candidate.
    fn rebuild(
        &self,
        remote: &Document,
        etag: &EntityTag,
        password: &[u8],
        now: u64,
    ) -> Result<ExchangeStep> {
        let (mut merged, summary) =
            self.local
                .merge_candidate(&self.base, remote, now, self.resolution)?;
        match merged.validate(now) {
            Ok(()) => {}
            Err(SyncError::References) => {
                return Ok(ExchangeStep::References(PendingReferences {
                    remote: remote.clone(),
                    etag: etag.clone(),
                    summary,
                }));
            }
            Err(error) => return Err(error),
        }
        let mut reviewed = references::summary(&self.original, &merged, summary.conflicts);
        reviewed.diverged = summary.diverged;
        let summary = reviewed;
        let previous = self.remote_prior.as_ref().unwrap_or(remote);
        merged.retain_previous(previous, now)?;
        if !self.readdress && merged.encode(now)?.as_slice() == previous.encode(now)?.as_slice() {
            return Ok(ExchangeStep::AlreadyCurrent(Acknowledged {
                operation: self.operation,
                document: merged,
                etag: etag.clone(),
                summary,
                folds: self.folds.clone(),
            }));
        }
        let ciphertext = merged.encrypt(password, now)?;
        Ok(ExchangeStep::Upload(PendingUpload {
            operation: self.operation,
            document: merged,
            ciphertext,
            condition: PublicationCondition::Match(etag.clone()),
            summary,
            folds: self.folds.clone(),
            replace: false,
        }))
    }
    /// Resolve an ambiguous merge by selecting one complete configuration.
    /// Later concurrent cloud writes are read again and may need a new choice.
    pub fn resolve_divergence(
        &mut self,
        direction: Divergence,
        password: &[u8],
        now: u64,
    ) -> Result<ExchangeStep> {
        if direction == Divergence::Unresolved {
            return Err(invalid("resolve.unresolved_direction"));
        }
        let (remote, etag) = match (self.remote.clone(), self.etag.clone()) {
            (Some(remote), Some(etag)) => (remote, etag),
            _ => return Err(SyncError::Changed),
        };
        // An explicit overwrite direction selects one complete configuration,
        // so group/jump/bookmark references cannot be left half merged.
        let chosen = if direction == Divergence::PreferRemote {
            remote.clone()
        } else {
            self.local_choice
                .clone()
                .unwrap_or_else(|| self.local.clone())
        };
        let stamp = Stamp::next(
            self.local
                .items
                .iter()
                .chain(remote.items.iter())
                .map(|i| &i.stamp)
                .max(),
            &self.actor,
            now,
        )?;
        let mut items: BTreeMap<_, _> = chosen
            .items
            .into_iter()
            .map(|i| (i.id.clone(), i))
            .collect();
        for item in self.local.items.iter().chain(remote.items.iter()) {
            items.entry(item.id.clone()).or_insert_with(|| Item {
                id: item.id.clone(),
                stamp: stamp.clone(),
                value: None,
            });
        }
        // Command history is never deleted by a direction choice: it keeps its clear-epoch
        // CRDT on both sides. A side without history contributes nothing, but it must not
        // turn the unit into a tombstone — the document validator rejects one, and the
        // device that has no history of its own still has to receive the cloud's.
        let history = match (
            self.local
                .items
                .iter()
                .find(|i| i.id == super::super::HISTORY),
            remote.items.iter().find(|i| i.id == super::super::HISTORY),
        ) {
            (Some(a), Some(b)) => Some(
                crate::command_history::merge_sync_payload(
                    projection::history(a)?,
                    projection::history(b)?,
                )
                .map_err(|_| invalid("resolve.history"))?,
            ),
            (Some(only), None) | (None, Some(only)) => {
                Some(Zeroizing::new(projection::history(only)?.to_vec()))
            }
            (None, None) => None,
        };
        if let Some(history) = history {
            let item = items
                .entry(super::super::HISTORY.into())
                .or_insert_with(|| Item {
                    id: super::super::HISTORY.into(),
                    stamp: stamp.clone(),
                    value: None,
                });
            item.value = Some(Bundle {
                records: BTreeMap::from([(super::super::HISTORY.into(), history.to_vec())]),
            });
        }
        for item in items.values_mut() {
            item.stamp = stamp.clone();
        }
        self.local = Document {
            version: 2,
            collection: chosen.collection,
            items: items.into_values().collect(),
            snapshots: remote.snapshots.clone(),
        };
        self.local.validate(now)?;
        self.base = remote.clone();
        self.local_choice = None;
        self.resolution = Divergence::Unresolved;
        self.rebuild(&remote, &etag, password, now)
    }
}
impl PendingUpload {
    pub(super) fn resolved(
        operation: u128,
        document: Document,
        ciphertext: Vec<u8>,
        etag: EntityTag,
        summary: MergeSummary,
        folds: BTreeMap<String, String>,
    ) -> Self {
        Self {
            operation,
            document,
            ciphertext,
            condition: PublicationCondition::Match(etag),
            summary,
            folds,
            replace: false,
        }
    }
    pub(super) fn initial(document: Document, ciphertext: Vec<u8>) -> Self {
        Self {
            operation: rand::random(),
            document,
            ciphertext,
            condition: PublicationCondition::CreateOnly,
            summary: MergeSummary::default(),
            folds: BTreeMap::new(),
            replace: false,
        }
    }
    pub fn collection(&self) -> &str {
        self.document.collection()
    }
    pub fn ciphertext(&self) -> &[u8] {
        &self.ciphertext
    }
    pub fn condition(&self) -> &PublicationCondition {
        &self.condition
    }
    pub fn summary(&self) -> MergeSummary {
        self.summary.clone()
    }
    /// Whether this publication replaces a cloud object this device could
    /// not open (see [`Exchange::accept_replace`]) rather than merging.
    pub fn replaces_unreadable(&self) -> bool {
        self.replace
    }
    /// An upload that broke off, or a MOVE whose answer was lost, has UNKNOWN
    /// outcome, not success or confirmed precondition failure. The driver
    /// re-reads before any later publication. A final path without an ETag
    /// is acknowledged only with the validator of the bytes read back after
    /// it, never with a fabricated server tag.
    pub fn acknowledge(self, etag: EntityTag) -> Acknowledged {
        Acknowledged {
            operation: self.operation,
            document: self.document,
            etag,
            summary: self.summary,
            folds: self.folds,
        }
    }
}

#[cfg(test)]
pub(super) fn http_fixture_upload(condition: PublicationCondition) -> PendingUpload {
    PendingUpload {
        operation: 0,
        document: Document::empty("0123456789abcdef0123456789abcdef").unwrap(),
        ciphertext: vec![0x81, 0x93, 0x67],
        condition,
        summary: MergeSummary::default(),
        folds: BTreeMap::new(),
        replace: false,
    }
}
