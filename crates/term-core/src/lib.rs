//! SSH terminal state. No local process or shell is created by this crate.
mod commands;
pub mod decorations;
pub use commands::CommandRange;
mod history;
mod input;
pub mod integration;
pub mod notifications;
pub mod preferences;
mod search;
mod shell;
pub use shell::{ShellContext, ShellPhase};
mod working_directory;
pub use history::HistoryStats;
pub use input::{
    InputError, Key, KeyEvent, KeyKind, Modifiers, MouseAction, MouseButton, MouseEvent, PastePlan,
};
pub use search::{SearchDocument, SearchError, SearchHit, SearchIndex, TextPoint};
use std::sync::Arc;
use std::time::Instant;
pub use working_directory::{
    RemotePathError, WorkingDirectory, relative_remote_path, resolve_remote_path,
    resolve_remote_reference,
};

use alacritty_terminal::{
    Term,
    event::{Event, EventListener},
    grid::{Dimensions, Scroll},
    index::{Column, Line, Point},
    term::{Config, Osc52, TermMode, cell::Flags},
    vte::ansi::{Color, Processor},
};
use parking_lot::Mutex;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum TerminalError {
    #[error("终端行列必须在 2..=4096，且可见单元格不得超过 1048576")]
    InvalidSize,
    #[error("终端临时历史不可用：{0}")]
    History(#[from] std::io::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Size {
    pub columns: u16,
    pub rows: u16,
}
impl Size {
    pub fn new(columns: u16, rows: u16) -> Result<Self, TerminalError> {
        if !(2..=4096).contains(&columns)
            || !(2..=4096).contains(&rows)
            || u32::from(columns) * u32::from(rows) > 1_048_576
        {
            return Err(TerminalError::InvalidSize);
        }
        Ok(Self { columns, rows })
    }
}
impl Dimensions for Size {
    fn columns(&self) -> usize {
        usize::from(self.columns)
    }
    fn screen_lines(&self) -> usize {
        usize::from(self.rows)
    }
    fn total_lines(&self) -> usize {
        self.screen_lines()
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CellColor {
    Named(u16),
    Indexed(u8),
    Rgb(u8, u8, u8),
}
impl From<Color> for CellColor {
    fn from(color: Color) -> Self {
        match color {
            Color::Named(v) => Self::Named(v as u16),
            Color::Indexed(v) => Self::Indexed(v),
            Color::Spec(v) => Self::Rgb(v.r, v.g, v.b),
        }
    }
}

#[derive(Clone, PartialEq, Eq)]
pub struct Cell {
    pub text: String,
    pub foreground: CellColor,
    pub background: CellColor,
    pub flags: u16,
    pub wide_spacer: bool,
    /// Shared passive OSC 8 metadata; never part of copied/exported text.
    pub hyperlink: Option<alacritty_terminal::term::cell::Hyperlink>,
}
impl std::fmt::Debug for Cell {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Cell")
            .field("flags", &self.flags)
            .field("wide_spacer", &self.wide_spacer)
            .finish_non_exhaustive()
    }
}
#[derive(Clone, PartialEq, Eq)]
pub struct Snapshot {
    pub working_directory: Option<WorkingDirectory>,
    pub size: Size,
    pub cells: Vec<Cell>,
    pub cursor_column: usize,
    /// May be outside the viewport while the user is viewing history.
    pub cursor_row: i64,
    pub cursor_visible: bool,
    pub cursor_shape: u8,
    pub cursor_blink: bool,
    pub osc52_enabled: bool,
    pub right_click_paste: bool,
    pub copy_on_selection: bool,
    pub image_paste_shortcut: String,
    pub palette: Vec<Option<[u8; 3]>>,
    pub mouse_reporting: bool,
    pub alternate_screen: bool,
    pub history_lines: usize,
    pub display_offset: usize,
    pub revision: u64,
    pub content_revision: u64,
    pub output_lines: u64,
    pub size_locked: bool,
}
impl std::fmt::Debug for Snapshot {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("Snapshot")
            .field("size", &self.size)
            .field("revision", &self.revision)
            .field("content_revision", &self.content_revision)
            .field("history_lines", &self.history_lines)
            .field("display_offset", &self.display_offset)
            .finish_non_exhaustive()
    }
}
impl Snapshot {
    /// Visible physical rows, useful for regression tests; not full-history export.
    pub fn text(&self) -> String {
        self.cells
            .chunks(usize::from(self.size.columns))
            .map(|row| {
                row.iter()
                    .filter(|c| !c.wide_spacer)
                    .map(|c| c.text.as_str())
                    .collect::<String>()
                    .trim_end()
                    .to_owned()
            })
            .collect::<Vec<_>>()
            .join("\n")
    }
}

pub const MAX_CLIPBOARD_BYTES: usize = 10 * 1024 * 1024;
struct EventBuffer {
    notices: notifications::Engine,
    shell: shell::ShellState,
    integration: Option<integration::State>,
    submissions: Vec<integration::Submission>,
    commands: commands::Commands,
    working_directory: Option<WorkingDirectory>,
    directory_revision: u64,
    events: Vec<Event>,
    clipboard_rejections: usize,
    osc52_enabled: bool,
}
impl EventBuffer {
    fn set_directory(&mut self, directory: Option<WorkingDirectory>) {
        if self.working_directory != directory {
            self.working_directory = directory;
            self.directory_revision = self.directory_revision.wrapping_add(1);
        }
    }
}
#[derive(Clone)]
struct Collector(Arc<Mutex<EventBuffer>>);
impl EventListener for Collector {
    fn send_event(&self, event: Event) {
        let event = match event {
            Event::Bell => {
                self.0.lock().notices.bell(Instant::now());
                return;
            }
            Event::Notification { title, body } => {
                self.0.lock().notices.osc(&title, &body, Instant::now());
                return;
            }
            Event::NotificationLine(line) => {
                self.0.lock().notices.line(&line, Instant::now());
                return;
            }
            Event::ShellIntegration(packet) => {
                let mut state = self.0.lock();
                if let Some(integration) = &mut state.integration {
                    let accepted = match packet {
                        Some(packet) => {
                            integration.report(&zeroize::Zeroizing::new(packet), Instant::now())
                        }
                        None => {
                            integration.invalidate();
                            None
                        }
                    };
                    if let Some(accepted) = accepted {
                        // The SSH actor drains after each feed. Overflow drops
                        // qualification, never terminal bytes or live input.
                        if state.submissions.len() < 32 {
                            state.submissions.push(accepted);
                        }
                    }
                }
                return;
            }
            Event::ShellMarker(marker) => {
                let mut state = self.0.lock();
                state.shell.apply(marker);
                if matches!(marker, alacritty_terminal::vte::ansi::ShellMarker::Invalid) {
                    state.commands.invalidate();
                }
                return;
            }
            Event::CommandBoundary(boundary) => {
                self.0.lock().commands.apply(boundary);
                return;
            }
            Event::CommandBoundaryInvalid => {
                let mut state = self.0.lock();
                // Grid/output anchors can be invalidated by a redraw/reflow.
                // They are independent of the nonce-bound Readline buffer.
                // RIS/alternate-screen and malformed private packets already
                // emit ShellIntegration(None) and still revoke that proof.
                state.commands.abort();
                return;
            }
            Event::WorkingDirectory(uri) => {
                self.0
                    .lock()
                    .set_directory(uri.as_deref().and_then(WorkingDirectory::parse));
                return;
            }
            Event::ClipboardStore(_, ref text) if text.len() > MAX_CLIPBOARD_BYTES => {
                self.0.lock().clipboard_rejections += 1;
                return;
            }
            Event::ClipboardLoad(kind, formatter) => {
                let state = Arc::downgrade(&self.0);
                Event::ClipboardLoad(
                    kind,
                    Arc::new(move |text| {
                        let Some(state) = state.upgrade() else {
                            return String::new();
                        };
                        let mut state = state.lock();
                        if !state.osc52_enabled {
                            return String::new();
                        }
                        if text.len() > MAX_CLIPBOARD_BYTES {
                            state.clipboard_rejections += 1;
                            return String::new();
                        }
                        drop(state);
                        formatter(text)
                    }),
                )
            }
            event => event,
        };
        self.0.lock().events.push(event);
    }
}

pub struct Terminal {
    term: Term<Collector>,
    parser: Processor,
    events: Collector,
    size: Size,
    revision: u64,
    config: Config,
    cell_pixels: (u16, u16),
    history: history::HistoryPager,
    content_revision: u64,
    output_lines: u64,
    size_locked: bool,
    /// This PTY is a tmux client: the alternate screen and mouse reporting
    /// on it are tmux's own, not a TUI's. The private Readline proof then
    /// relies on the helper's packets (through tmux passthrough) alone.
    tmux_client: bool,
    user_colors: Option<preferences::Colors>,
    right_click_paste: bool,
    copy_on_selection: bool,
    image_paste_shortcut: String,
}
impl Terminal {
    pub fn new(size: Size, history_lines: usize) -> Result<Self, TerminalError> {
        let size = Size::new(size.columns, size.rows)?;
        let events = Collector(Arc::new(Mutex::new(EventBuffer {
            notices: notifications::Engine::default(),
            shell: Default::default(),
            integration: None,
            submissions: Vec::new(),
            commands: Default::default(),
            working_directory: None,
            directory_revision: 0,
            events: Vec::new(),
            clipboard_rejections: 0,
            osc52_enabled: true,
        })));
        let config = Config {
            scrolling_history: history_lines,
            kitty_keyboard: true,
            osc52: Osc52::CopyPaste,
            ..Config::default()
        };
        let term = Term::new(config.clone(), &size, events.clone());
        Ok(Self {
            term,
            parser: Processor::new(),
            events,
            size,
            revision: 0,
            config,
            cell_pixels: (8, 16),
            history: history::HistoryPager::new(history::DEFAULT_RAM_HISTORY_ROWS)?,
            content_revision: 0,
            output_lines: 0,
            size_locked: false,
            tmux_client: false,
            user_colors: None,
            right_click_paste: false,
            copy_on_selection: false,
            image_paste_shortcut: r#"{"enabled":true,"key":"KeyV","modifiers":6}"#.into(),
        })
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Result<(), TerminalError> {
        self.history.check()?;
        for chunk in bytes.chunks(4096) {
            let scrolls = self.term.history_scrolls();
            self.parser.advance(&mut self.term, chunk);
            self.output_lines = self
                .output_lines
                .saturating_add(self.term.history_scrolls().saturating_sub(scrolls));
            self.checkpoint_history(false)?;
        }
        if !bytes.is_empty() {
            self.events.0.lock().notices.activity(Instant::now());
            self.revision = self.revision.wrapping_add(1);
            self.content_revision = self.content_revision.wrapping_add(1);
        }
        Ok(())
    }

    /// Call from an actor timer even if no further SSH output arrives.
    pub fn flush_expired_sync(&mut self, now: Instant) -> bool {
        if self
            .parser
            .sync_timeout()
            .sync_timeout()
            .is_some_and(|deadline| now >= deadline)
        {
            let scrolls = self.term.history_scrolls();
            self.parser.stop_sync(&mut self.term);
            self.output_lines = self
                .output_lines
                .saturating_add(self.term.history_scrolls().saturating_sub(scrolls));
            self.content_revision = self.content_revision.wrapping_add(1);
            self.revision = self.revision.wrapping_add(1);
            true
        } else {
            false
        }
    }

    /// Archive the old screen and reset parser, modes, cursor and protocol stacks
    /// for a new remote PTY. Old text remains in bounded history, without synthetic bytes.
    pub fn begin_new_generation(&mut self) {
        self.parser.stop_sync(&mut self.term);
        if self.term.mode().contains(TermMode::ALT_SCREEN) {
            let rows: Vec<_> = (0..self.size.screen_lines())
                .map(|i| self.term.grid()[Line(i as i32)].clone())
                .collect();
            self.term.swap_alt();
            self.term.grid_mut().cursor = Default::default();
            self.term.grid_mut().clear_viewport();
            for (i, row) in rows.into_iter().enumerate() {
                self.term.grid_mut()[Line(i as i32)] = row;
            }
        }
        self.term.grid_mut().cursor = Default::default();
        self.term.grid_mut().saved_cursor = Default::default();
        self.term.grid_mut().clear_viewport();
        let mut fresh = Term::new(self.config.clone(), &self.size, self.events.clone());
        std::mem::swap(fresh.grid_mut(), self.term.grid_mut());
        self.term = fresh;
        // Deferred old synchronized output may itself have generated notices.
        // Retire them after flushing, before the new PTY can publish anything.
        self.events.0.lock().notices.reset();
        let rules = self.events.0.lock().notices.rules_enabled();
        self.term.set_notification_rules(rules);
        self.content_revision = self.content_revision.wrapping_add(1);
        self.parser = Processor::new();
        self.events.0.lock().events.clear();
        self.events.0.lock().set_directory(None);
        self.events.0.lock().shell.invalidate();
        self.configure_integration(None);
        self.set_tmux_client(false);
        self.events.0.lock().commands.invalidate();
        self.revision = self.revision.wrapping_add(1);
    }

    /// Commit already-received synchronized output when the stream ends.
    pub fn finish_stream(&mut self) {
        self.events.0.lock().notices.disconnect();
        self.parser.stop_sync(&mut self.term);
        self.events.0.lock().set_directory(None);
        self.events.0.lock().shell.invalidate();
        self.configure_integration(None);
        self.set_tmux_client(false);
        self.events.0.lock().commands.abort();
        self.content_revision = self.content_revision.wrapping_add(1);
        self.revision = self.revision.wrapping_add(1);
    }

    pub fn resize(&mut self, size: Size) -> Result<(), TerminalError> {
        let size = Size::new(size.columns, size.rows)?;
        if self.size != size && !self.size_locked {
            // Geometry/reflow does not edit Readline's line or cursor. The
            // helper still compares the entire real line before accepting a
            // controlled edit; losing proof here strands an idle prompt after
            // the renderer's initial PTY resize (its PS1 redraw is a replay).
            self.events.0.lock().shell.invalidate();
            let command_reflow = self
                .events
                .0
                .lock()
                .commands
                .prepare_reflow(self.term.grid(), self.size.columns);
            self.history.check()?;
            if self
                .history
                .needs_reflow_paging(self.term.grid().history_size())
            {
                let history = &mut self.history;
                self.term
                    .resize_with_reflow_hook(size, &mut |row| history.page_reflow_row(row));
            } else {
                self.term.resize(size);
            }
            self.size = size;
            self.content_revision = self.content_revision.wrapping_add(1);
            self.checkpoint_history(true)?;
            self.events.0.lock().commands.restore_reflow(
                command_reflow,
                self.term.grid(),
                self.size.columns,
            );
            if let Err(error) = self.history.check() {
                self.events.0.lock().commands.invalidate();
                return Err(error.into());
            }
            self.revision = self.revision.wrapping_add(1);
        }
        Ok(())
    }

    pub fn scroll(&mut self, delta: i32) -> Result<(), TerminalError> {
        self.checkpoint_history(true)?;
        self.term.scroll_display(Scroll::Delta(delta));
        self.revision = self.revision.wrapping_add(1);
        Ok(())
    }

    /// Drain after each input batch; platform requests are adapted by the bridge.
    /// Never log these events: clipboard payloads and terminal replies may be sensitive.
    pub fn take_events(&mut self) -> Vec<Event> {
        std::mem::take(&mut self.events.0.lock().events)
    }

    pub fn working_directory(&self) -> Option<WorkingDirectory> {
        self.events.0.lock().working_directory.clone()
    }
    pub fn configure_integration(&mut self, nonce: Option<integration::Nonce>) {
        let mut state = self.events.0.lock();
        state.integration = nonce.map(integration::State::new);
        state.submissions.clear();
    }
    /// Marks this PTY as a tmux client for the current connection. tmux keeps
    /// the outer terminal in its own alternate screen with mouse reporting
    /// on, so those two modes no longer mean "a TUI owns the input": the
    /// helper's private packets (carried through tmux's passthrough) are the
    /// only proof, and a TUI started inside a pane still revokes it through
    /// the helper's execution report before that program runs.
    pub fn set_tmux_client(&mut self, enabled: bool) {
        self.tmux_client = enabled;
        self.term.hspterm_set_integration_in_alt_screen(enabled);
    }
    pub fn tmux_client(&self) -> bool {
        self.tmux_client
    }
    pub fn invalidate_integration(&self) {
        if let Some(state) = &mut self.events.0.lock().integration {
            state.invalidate();
        }
    }
    pub fn integration_proof(&self) -> Option<integration::Proof> {
        let mut events = self.events.0.lock();
        let state = events.integration.as_mut()?;
        state.expire(Instant::now());
        if !self.integration_mode_safe() {
            if state.proof().is_some() || state.deadline().is_some() {
                state.invalidate();
            }
            return None;
        }
        state.proof()
    }
    pub fn integration_input(&self) -> Option<(integration::Proof, zeroize::Zeroizing<String>)> {
        self.integration_proof()?;
        self.events.0.lock().integration.as_ref()?.input()
    }
    pub fn integration_status(&self) -> &'static str {
        let ready = self.integration_proof().is_some();
        let events = self.events.0.lock();
        let Some(state) = &events.integration else {
            return "ShellUnavailable";
        };
        if !self.integration_mode_safe() {
            return "TerminalMode";
        }
        if ready {
            "Ready"
        } else if !state.has_prompt() {
            "WaitingForHelper"
        } else {
            "InputStateUnknown"
        }
    }
    pub fn integration_revision(&self) -> u64 {
        self.events
            .0
            .lock()
            .integration
            .as_ref()
            .map_or(0, integration::State::revision)
    }
    pub fn integration_deadline(&self) -> Option<Instant> {
        self.events
            .0
            .lock()
            .integration
            .as_ref()
            .and_then(integration::State::deadline)
    }
    pub fn expire_integration(&self, now: Instant) {
        if let Some(state) = &mut self.events.0.lock().integration {
            state.expire(now);
        }
    }
    pub fn integration_outcome(&self, request: u64) -> Option<bool> {
        self.events.0.lock().integration.as_ref()?.outcome(request)
    }
    pub fn plan_integration(
        &self,
        proof: integration::Proof,
        edit: integration::Edit<'_>,
        empty: bool,
    ) -> Result<integration::Plan, integration::Failure> {
        self.integration_proof()
            .ok_or(integration::Failure::Unavailable)?;
        let mut events = self.events.0.lock();
        let state = events
            .integration
            .as_mut()
            .ok_or(integration::Failure::Unavailable)?;
        if empty && state.prefix() != Some("") {
            return Err(integration::Failure::Changed);
        }
        state.plan(proof, edit, Instant::now())
    }
    pub fn take_integration_submissions(&self) -> Vec<integration::Submission> {
        std::mem::take(&mut self.events.0.lock().submissions)
    }
    /// Observe actual encoded bytes in the owning SSH actor, before writing.
    /// Complex edits do not get reconstructed from the screen or key guesses.
    pub fn observe_integration_key(&self, key: &KeyEvent, encoded: &[u8]) {
        if encoded.is_empty() {
            return;
        }
        if !self.integration_mode_safe() {
            self.invalidate_integration();
            return;
        }
        let mut events = self.events.0.lock();
        let Some(state) = &mut events.integration else {
            return;
        };
        let m = key.modifiers;
        if m.control || m.alt || m.super_key || m.hyper || m.meta {
            state.invalidate();
            return;
        }
        match key.key {
            Key::Enter if !m.shift && (encoded == b"\r" || encoded == b"\n") => {
                state.submitted_enter(Instant::now())
            }
            Key::Backspace if encoded == b"\x7f" || encoded == b"\x08" => {
                let _ = state.backspace();
            }
            Key::Character(_) => match std::str::from_utf8(encoded) {
                Ok(text) => {
                    let _ = state.typed(text);
                }
                Err(_) => state.invalidate(),
            },
            // Plain caret movement never edits the mirrored Readline line, so
            // the suggestion proof and prefix stay exact (shift-select and
            // modified arrows stay fail-closed below). This is what keeps
            // candidates alive after click-to-cursor replays and arrow edits.
            Key::Left if !m.shift => state.caret(integration::CaretMove::Left),
            Key::Right if !m.shift => state.caret(integration::CaretMove::Right),
            Key::Home if !m.shift => state.caret(integration::CaretMove::Home),
            Key::End if !m.shift => state.caret(integration::CaretMove::End),
            _ => state.invalidate(),
        }
    }
    pub fn observe_integration_text(&self, encoded: &[u8]) {
        if !self.integration_mode_safe() {
            self.invalidate_integration();
            return;
        }
        let mut events = self.events.0.lock();
        if let Some(state) = &mut events.integration {
            match std::str::from_utf8(encoded) {
                Ok(text) => {
                    let _ = state.typed(text);
                }
                Err(_) => state.invalidate(),
            }
        }
    }
    fn integration_mode_safe(&self) -> bool {
        // Outside a tmux client the alternate screen and mouse reporting are
        // a TUI's; inside one they are tmux's own for the whole attachment.
        let unsafe_modes = if self.tmux_client {
            TermMode::KITTY_KEYBOARD_PROTOCOL
        } else {
            TermMode::ALT_SCREEN | TermMode::MOUSE_MODE | TermMode::KITTY_KEYBOARD_PROTOCOL
        };
        !self.term.mode().intersects(unsafe_modes) && self.term.modify_other_keys() == 0
    }

    pub fn shell_context(&self) -> ShellContext {
        self.events.0.lock().shell.context
    }
    /// Metadata only, no materialization of any cold terminal row.
    pub fn command_ranges(&self) -> Vec<CommandRange> {
        if self.term.mode().contains(TermMode::ALT_SCREEN) {
            return Vec::new();
        }
        self.events
            .0
            .lock()
            .commands
            .ranges(self.term.grid(), self.size.columns)
    }
    pub fn command_document(
        &self,
        id: u64,
    ) -> Result<(SearchDocument, CommandRange), TerminalError> {
        if self.term.mode().contains(TermMode::ALT_SCREEN) {
            return Err(std::io::Error::other("备用屏幕没有可靠命令输出范围").into());
        }
        self.events
            .0
            .lock()
            .commands
            .document(id, self.term.grid(), self.size.columns, || self.document())
    }

    /// Small metadata snapshot; does not materialize any grid or cold history row.
    pub fn directory_context(&self) -> (u64, Option<WorkingDirectory>) {
        let state = self.events.0.lock();
        (state.directory_revision, state.working_directory.clone())
    }

    pub fn directory_revision(&self) -> u64 {
        self.events.0.lock().directory_revision
    }

    /// Disable both directions, including outstanding clipboard read callbacks.
    pub fn set_osc52_enabled(&mut self, enabled: bool) {
        let mut events = self.events.0.lock();
        events.osc52_enabled = enabled;
        if !enabled {
            events
                .events
                .retain(|e| !matches!(e, Event::ClipboardStore(..) | Event::ClipboardLoad(..)));
        }
        drop(events);
        self.config.osc52 = if enabled {
            Osc52::CopyPaste
        } else {
            Osc52::Disabled
        };
        self.term.set_options(self.config.clone());
    }
    /// Persistent defaults do not erase remote OSC/DECSCUSR overrides and never
    /// resize/truncate active history. The line limit applies at creation only.
    pub fn set_preferences(
        &mut self,
        value: &preferences::Settings,
    ) -> Result<(), preferences::PreferencesError> {
        self.apply_preferences(&value.validated()?);
        Ok(())
    }
    pub fn apply_preferences(&mut self, validated: &preferences::Validated) {
        use alacritty_terminal::vte::ansi::{CursorShape, CursorStyle};
        let value = validated.settings();
        self.term.set_notification_rules(
            value.notifications.enabled && !value.notifications.rules.is_empty(),
        );
        self.events
            .0
            .lock()
            .notices
            .configure(validated.notifications());
        self.config.default_cursor_style = CursorStyle {
            shape: match value.cursor_shape.as_str() {
                "underline" => CursorShape::Underline,
                "beam" => CursorShape::Beam,
                _ => CursorShape::Block,
            },
            blinking: value.cursor_blink,
        };
        self.user_colors = Some(value.colors.clone());
        self.right_click_paste = value.right_click_paste;
        self.copy_on_selection = value.copy_on_selection;
        self.image_paste_shortcut = serde_json::to_string(&value.image_paste_shortcut)
            .expect("validated shortcut is serializable");
        self.set_osc52_enabled(value.osc52);
        self.revision = self.revision.wrapping_add(1);
    }
    pub fn notification_deadline(&self) -> Option<Instant> {
        self.events.0.lock().notices.deadline()
    }
    pub fn notification_policy(&self) -> u64 {
        self.events.0.lock().notices.policy()
    }
    pub fn flush_notifications(&mut self, now: Instant) {
        self.events.0.lock().notices.flush(now);
    }
    pub fn take_notifications(&mut self) -> Vec<notifications::Notice> {
        self.events.0.lock().notices.take()
    }
    pub fn take_clipboard_rejections(&mut self) -> usize {
        std::mem::take(&mut self.events.0.lock().clipboard_rejections)
    }

    pub fn encode_key(&self, event: &KeyEvent) -> Result<Vec<u8>, InputError> {
        input::key(*self.term.mode(), self.term.modify_other_keys(), event)
    }
    /// Committed IME text uses the negotiated keyboard protocol too.
    pub fn encode_text(&self, text: &str) -> Result<Vec<u8>, InputError> {
        let mut result = Vec::new();
        for character in text.chars() {
            result.extend(self.encode_key(&KeyEvent::press(Key::Character(character)))?);
        }
        Ok(result)
    }
    pub fn set_cell_pixels(&mut self, width: u16, height: u16) {
        self.cell_pixels = (width.max(1), height.max(1));
    }
    /// Reply in the network actor, never by a UI callback into that same actor.
    pub fn protocol_reply(&self, event: &Event) -> Option<String> {
        use alacritty_terminal::{event::WindowSize, vte::ansi::Rgb};
        match event {
            Event::PtyWrite(reply) => Some(reply.clone()),
            Event::ColorRequest(index, formatter) => {
                let color = if *index < 269 {
                    self.term.colors()[*index]
                } else {
                    None
                };
                let argb = self
                    .user_colors
                    .as_ref()
                    .and_then(|c| c.color(*index))
                    .map(|c| 0xff000000 | c)
                    .unwrap_or_else(|| default_color(*index));
                Some(formatter(color.unwrap_or(Rgb {
                    r: (argb >> 16) as u8,
                    g: (argb >> 8) as u8,
                    b: argb as u8,
                })))
            }
            Event::TextAreaSizeRequest(formatter) => Some(formatter(WindowSize {
                num_lines: self.size.rows,
                num_cols: self.size.columns,
                cell_width: self.cell_pixels.0,
                cell_height: self.cell_pixels.1,
            })),
            _ => None,
        }
    }
    pub fn encode_mouse(&self, event: MouseEvent) -> Vec<u8> {
        input::mouse(*self.term.mode(), self.size.columns, self.size.rows, event)
    }
    pub fn prepare_paste(&self, text: &str, confirmed: bool) -> Result<PastePlan, InputError> {
        input::paste(self.bracketed_paste(), text, confirmed)
    }

    pub fn bracketed_paste(&self) -> bool {
        self.term.mode().contains(TermMode::BRACKETED_PASTE)
    }
    pub fn application_cursor(&self) -> bool {
        self.term.mode().contains(TermMode::APP_CURSOR)
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }
    pub fn sync_deadline(&self) -> Option<Instant> {
        self.parser.sync_timeout().sync_timeout()
    }
    pub fn focus_bytes(&self, focused: bool) -> Vec<u8> {
        if self.term.mode().contains(TermMode::FOCUS_IN_OUT) {
            if focused {
                b"\x1b[I".to_vec()
            } else {
                b"\x1b[O".to_vec()
            }
        } else {
            Vec::new()
        }
    }
    pub fn size(&self) -> Size {
        self.size
    }

    pub fn set_size_locked(&mut self, locked: bool) {
        self.size_locked = locked;
        self.invalidate_view();
    }
    pub fn size_locked(&self) -> bool {
        self.size_locked
    }
    pub fn invalidate_view(&mut self) {
        self.revision = self.revision.wrapping_add(1);
    }
    pub fn content_revision(&self) -> u64 {
        self.content_revision
    }
    pub fn document(&self) -> Result<SearchDocument, TerminalError> {
        self.history.check()?;
        Ok(SearchDocument::capture(
            self.content_revision,
            self.size.columns,
            self.term.grid().history_size(),
            self.term.grid(),
            self.history.fault_checker(),
        ))
    }
    /// Plain text of an inclusive cell range on content rows for copy. Row 0 is
    /// the oldest retained history line, so a selection reaching rows that
    /// scrolled out of the viewport copies those rows too. Wide-glyph spacers
    /// are skipped and combining marks stay with their base cell; a soft wrap
    /// adds no newline, a hard-wrapped intermediate row is trimmed and joined
    /// with `\n`, and the final row keeps its padding only when the selection
    /// stops before the last column — the same text the on-screen copy produced.
    /// `frame_history_lines` / `frame_output_lines` describe the frame the
    /// caller's row coordinates came from: lines the history limit dropped
    /// since then shift the content rows down by that count. Rows outside the
    /// retained content are skipped, never invented.
    pub fn selection_text(
        &self,
        start: TextPoint,
        end: TextPoint,
        frame_history_lines: usize,
        frame_output_lines: u64,
    ) -> Result<String, TerminalError> {
        self.history.check()?;
        let invalid = || {
            std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "选区范围无效或位于宽字符内部",
            )
            .into()
        };
        if start.column >= self.size.columns
            || end.column >= self.size.columns
            || (start.row, start.column) > (end.row, end.column)
        {
            return Err(invalid());
        }
        let grid = self.term.grid();
        let history = grid.history_size();
        let total = grid.total_lines() as i64;
        let grew = history as i64 - frame_history_lines as i64;
        let scrolled =
            i64::try_from(self.output_lines.saturating_sub(frame_output_lines)).unwrap_or(i64::MAX);
        let dropped = if grew < 0 {
            -grew
        } else {
            (scrolled - grew).max(0)
        };
        let columns = usize::from(self.size.columns);
        let mut utf8 = [0u8; 4];
        let mut out = String::new();
        let first = i64::from(start.row) - dropped;
        let last = i64::from(end.row) - dropped;
        for row in first..=last {
            if row < 0 || row >= total {
                continue;
            }
            let cells = &grid[Line(row as i32 - history as i32)];
            if cells.len() != columns {
                return Err(invalid());
            }
            let begin = if row == first {
                usize::from(start.column)
            } else {
                0
            };
            let limit = if row == last {
                (usize::from(end.column) + 1).min(columns)
            } else {
                columns
            };
            // The Dart selection snaps its start off a wide glyph's trailing
            // half; landing on one means the grid changed under the frame.
            if cells[Column(begin)]
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                return Err(invalid());
            }
            let wrap = cells
                .last()
                .is_some_and(|c| c.flags.contains(Flags::WRAPLINE));
            let mut text = String::new();
            for cell in &cells[Column(begin)..Column(limit)] {
                if cell
                    .flags
                    .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
                {
                    continue;
                }
                text.push_str(cell.c.encode_utf8(&mut utf8));
                if let Some(chars) = cell.zerowidth() {
                    for character in chars {
                        text.push_str(character.encode_utf8(&mut utf8));
                    }
                }
            }
            if !wrap && limit == columns {
                text.truncate(text.trim_end_matches(' ').len());
            }
            out.push_str(&text);
            if row < last && !wrap && row + 1 < total {
                out.push('\n');
            }
        }
        Ok(out)
    }
    pub fn seek(&mut self, top_row: usize) -> Result<(), TerminalError> {
        let history = self.term.grid().history_size();
        let target = history.saturating_sub(top_row.min(history));
        let delta = target as i32 - self.term.grid().display_offset() as i32;
        self.scroll(delta)
    }
    /// Called after synchronized-output flushes as well as ordinary feed batches.
    pub fn maintain_history(&mut self) -> Result<(), TerminalError> {
        self.checkpoint_history(false)
    }
    fn checkpoint_history(&mut self, full: bool) -> Result<(), TerminalError> {
        let (active, inactive) = self.term.grids_mut();
        self.history.checkpoint(active, full)?;
        self.history.checkpoint(inactive, full)?;
        Ok(())
    }
    pub fn history_stats(&self) -> HistoryStats {
        self.history.stats(self.term.grid())
    }
}

/// Cheap whole-frame probe (round-12): per-visible-row and scalar hashes
/// computed by borrowing the live grid. Never materializes Strings, so a
/// take that finds nothing visible changed costs one 8-byte word per row
/// instead of a full-screen `Snapshot` clone. The bridge keeps only this
/// struct between frames instead of a resident snapshot copy.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FrameFingerprint {
    pub revision: u64,
    /// Everything a mismatch republishes as a full frame: size, palette,
    /// modes, alt screen, theosc52/right-click/copy-on-selection switches.
    pub content: u64,
    /// Cursor geometry/style: changes must be delivered (the frame carries
    /// them as scalars) but never force a full-frame republication.
    pub cursor: u64,
    pub rows: Vec<u64>,
}

/// Probe result: the fingerprint to keep for the next call plus the
/// materialized snapshot when anything visible changed. `snapshot: None`
/// means the delivered frame is still current and only the revision needed
/// consuming.
#[derive(Clone)]
pub struct FrameProbe {
    pub fingerprint: FrameFingerprint,
    pub snapshot: Option<Snapshot>,
}

fn fnv(state: &mut u64, word: u64) {
    *state = (*state ^ word).wrapping_mul(0x100000001b3);
}

fn mix_color(state: &mut u64, color: Color) {
    match color {
        Color::Named(v) => {
            fnv(state, 1);
            fnv(state, u64::from(v as u16));
        }
        Color::Indexed(v) => {
            fnv(state, 2);
            fnv(state, u64::from(v));
        }
        Color::Spec(v) => {
            fnv(state, 3);
            fnv(
                state,
                u64::from(v.r) << 16 | u64::from(v.g) << 8 | u64::from(v.b),
            );
        }
    }
}

impl Terminal {
    pub fn frame_fingerprint(&self) -> FrameFingerprint {
        let grid = self.term.grid();
        let offset = grid.display_offset();
        let mut content: u64 = 0xcbf29ce484222325;
        let mut cursor: u64 = 0xcbf29ce484222325;
        fnv(&mut content, self.size.columns() as u64);
        fnv(&mut content, self.size.screen_lines() as u64);
        fnv(&mut content, offset as u64);
        fnv(&mut cursor, u64::from(grid.cursor.point.column.0 as u16));
        fnv(
            &mut cursor,
            u64::from(grid.cursor.point.line.0 as i16 as u16),
        );
        fnv(
            &mut cursor,
            u64::from(self.term.mode().contains(TermMode::SHOW_CURSOR) as u8),
        );
        fnv(
            &mut cursor,
            match self.term.cursor_style().shape {
                alacritty_terminal::vte::ansi::CursorShape::Block => 0,
                alacritty_terminal::vte::ansi::CursorShape::Underline => 1,
                alacritty_terminal::vte::ansi::CursorShape::Beam => 2,
                alacritty_terminal::vte::ansi::CursorShape::HollowBlock => 3,
                alacritty_terminal::vte::ansi::CursorShape::Hidden => 4,
            },
        );
        fnv(
            &mut cursor,
            u64::from(self.term.cursor_style().blinking as u8),
        );
        fnv(
            &mut content,
            u64::from(self.events.0.lock().osc52_enabled as u8),
        );
        fnv(&mut content, u64::from(self.right_click_paste as u8));
        fnv(&mut content, u64::from(self.copy_on_selection as u8));
        for byte in self.image_paste_shortcut.bytes() {
            fnv(&mut content, u64::from(byte));
        }
        fnv(
            &mut content,
            u64::from(self.term.mode().intersects(TermMode::MOUSE_MODE) as u8),
        );
        fnv(
            &mut content,
            u64::from(self.term.mode().contains(TermMode::ALT_SCREEN) as u8),
        );
        fnv(&mut content, grid.history_size() as u64);
        fnv(&mut content, self.output_lines);
        fnv(&mut content, u64::from(self.size_locked as u8));
        for index in 0..269usize {
            match self.term.colors()[index]
                .map(|v| [v.r, v.g, v.b])
                .or_else(|| {
                    self.user_colors
                        .as_ref()
                        .and_then(|c| c.color(index))
                        .map(|c| [(c >> 16) as u8, (c >> 8) as u8, c as u8])
                }) {
                Some([r, g, b]) => {
                    fnv(&mut content, 1);
                    fnv(
                        &mut content,
                        u64::from(r) << 16 | u64::from(g) << 8 | u64::from(b),
                    );
                }
                None => fnv(&mut content, 0),
            }
        }
        let mut rows = Vec::with_capacity(self.size.screen_lines());
        for row in 0..self.size.screen_lines() {
            let mut state: u64 = 0xcbf29ce484222325;
            for column in 0..self.size.columns() {
                let cell = &grid[Point::new(Line(row as i32 - offset as i32), Column(column))];
                fnv(&mut state, u64::from(cell.c as u32));
                if let Some(extra) = cell.zerowidth() {
                    fnv(&mut state, 0x7a_77 << 48);
                    for ch in extra {
                        fnv(&mut state, u64::from(*ch as u32));
                    }
                }
                mix_color(&mut state, cell.fg);
                mix_color(&mut state, cell.bg);
                fnv(&mut state, u64::from(cell.flags.bits()));
                if let Some(link) = cell.hyperlink() {
                    fnv(&mut state, 0x18 << 56);
                    for byte in link.id().as_bytes() {
                        fnv(&mut state, u64::from(*byte));
                    }
                    fnv(&mut state, 0x1d << 56);
                    for byte in link.uri().as_bytes() {
                        fnv(&mut state, u64::from(*byte));
                    }
                }
            }
            rows.push(state);
        }
        FrameFingerprint {
            revision: self.revision,
            content,
            cursor,
            rows,
        }
    }
    pub fn try_snapshot(&self) -> Result<Snapshot, TerminalError> {
        self.history.check()?;
        let snapshot = self.snapshot();
        self.history.check()?;
        Ok(snapshot)
    }
    pub fn snapshot(&self) -> Snapshot {
        let grid = self.term.grid();
        let offset = grid.display_offset();
        let mut cells = Vec::with_capacity(self.size.columns() * self.size.screen_lines());
        for row in 0..self.size.screen_lines() {
            for column in 0..self.size.columns() {
                let cell = &grid[Point::new(Line(row as i32 - offset as i32), Column(column))];
                let mut text = cell.c.to_string();
                if let Some(extra) = cell.zerowidth() {
                    text.extend(extra.iter());
                }
                cells.push(Cell {
                    text,
                    foreground: cell.fg.into(),
                    background: cell.bg.into(),
                    flags: cell.flags.bits(),
                    wide_spacer: cell.flags.contains(Flags::WIDE_CHAR_SPACER),
                    hyperlink: cell.hyperlink(),
                });
            }
        }
        // Mirror upstream RenderableCursor (vendor/alacritty_terminal
        // src/term/mod.rs): when the cursor rests on the trailing spacer of
        // a wide glyph the renderable column snaps back to the glyph's lead
        // cell, so clients paint the cursor block across both cells instead
        // of only the right half.
        let mut cursor_column = grid.cursor.point.column.0;
        if grid[grid.cursor.point]
            .flags
            .contains(Flags::WIDE_CHAR_SPACER)
        {
            cursor_column = cursor_column.saturating_sub(1);
        }
        Snapshot {
            working_directory: self.working_directory(),
            size: self.size,
            cells,
            cursor_column,
            cursor_row: i64::from(grid.cursor.point.line.0) + offset as i64,
            cursor_visible: self.term.mode().contains(TermMode::SHOW_CURSOR),
            cursor_shape: match self.term.cursor_style().shape {
                alacritty_terminal::vte::ansi::CursorShape::Block => 0,
                alacritty_terminal::vte::ansi::CursorShape::Underline => 1,
                alacritty_terminal::vte::ansi::CursorShape::Beam => 2,
                alacritty_terminal::vte::ansi::CursorShape::HollowBlock => 3,
                alacritty_terminal::vte::ansi::CursorShape::Hidden => 4,
            },
            cursor_blink: self.term.cursor_style().blinking,
            osc52_enabled: self.events.0.lock().osc52_enabled,
            right_click_paste: self.right_click_paste,
            copy_on_selection: self.copy_on_selection,
            image_paste_shortcut: self.image_paste_shortcut.clone(),
            palette: (0..269)
                .map(|i| {
                    self.term.colors()[i].map(|v| [v.r, v.g, v.b]).or_else(|| {
                        self.user_colors
                            .as_ref()
                            .and_then(|c| c.color(i))
                            .map(|c| [(c >> 16) as u8, (c >> 8) as u8, c as u8])
                    })
                })
                .collect(),
            mouse_reporting: self.term.mode().intersects(TermMode::MOUSE_MODE),
            alternate_screen: self.term.mode().contains(TermMode::ALT_SCREEN),
            history_lines: grid.history_size(),
            display_offset: offset,
            revision: self.revision,
            content_revision: self.content_revision,
            output_lines: self.output_lines,
            size_locked: self.size_locked,
        }
    }
}

pub fn default_color(index: usize) -> u32 {
    // Round-12 "bright & soft" default: Ubuntu MOTD blues/greens/cyans were
    // too dim on the old table. Hue separation between green/cyan/blue/
    // purple/yellow stays wide; every color keeps >=4.3:1 on 0x10151d.
    const ANSI: [u32; 16] = [
        0x262b36, 0xff6b6e, 0x6fe08c, 0xffd54d, 0x6db3ff, 0xcf8bff, 0x4fd8d0, 0xd8dee9, 0x7f8fae,
        0xff9298, 0xa5f3ae, 0xffe987, 0xa3c8ff, 0xe5b3ff, 0x8bf0ea, 0xffffff,
    ];
    let dim_of = |rgb: u32| {
        ((rgb >> 16 & 255) * 2 / 3) << 16 | ((rgb >> 8 & 255) * 2 / 3) << 8 | ((rgb & 255) * 2 / 3)
    };
    let rgb = match index {
        0..=15 => ANSI[index],
        16..=231 => {
            let n = index - 16;
            let c = |v| if v == 0 { 0 } else { 55 + 40 * v };
            (c(n / 36) << 16 | c(n / 6 % 6) << 8 | c(n % 6)) as u32
        }
        232..=255 => {
            let v = (8 + 10 * (index - 232)) as u32;
            v << 16 | v << 8 | v
        }
        256 | 267 => 0xe6ebf4,
        257 => 0x10151d,
        259..=266 => dim_of(ANSI[index - 259]),
        // Dim foreground — previously mislabeled as the background color,
        // disagreeing with preferences::Colors::color().
        268 => dim_of(0xe6ebf4),
        _ => 0xe6ebf4,
    };
    0xff000000 | rgb
}

/// The pre-round-12 default palette; load-time fingerprint migration in
/// storage-sync treats an exact match as "user never customized" and moves
/// it to the new default.
pub fn legacy_default_ansi() -> [u32; 16] {
    [
        0x1d2028, 0xf07178, 0xb6ec92, 0xffd37f, 0x8fbaff, 0xc792ea, 0x89ddff, 0xd8dee9, 0x6d7c9b,
        0xff8b92, 0xddffa7, 0xffe585, 0x9cc4ff, 0xe1acff, 0xa3f7ff, 0xffffff,
    ]
}

#[cfg(test)]
mod tests {
    use super::*;
    fn term() -> Terminal {
        Terminal::new(Size::new(40, 6).unwrap(), 100).unwrap()
    }

    #[test]
    fn fragmented_unicode_colors_combining_and_cursor() {
        let bytes = "\x1b[38;2;12;34;56m中e\u{301}\x1b[0m\x1b[2;4HX".as_bytes();
        let mut whole = term();
        whole.feed(bytes).unwrap();
        for chunk_size in 1..=bytes.len() {
            let mut split = term();
            for chunk in bytes.chunks(chunk_size) {
                split.feed(chunk).unwrap();
            }
            let a = split.snapshot();
            let b = whole.snapshot();
            assert_eq!(a.cells, b.cells);
            assert_eq!((a.cursor_row, a.cursor_column), (1, 4));
            assert_eq!(a.cells[0].foreground, CellColor::Rgb(12, 34, 56));
            assert!(a.cells[1].wide_spacer);
            assert_eq!(a.cells[2].text, "e\u{301}");
        }
    }

    #[test]
    fn alternate_screen_restores_primary_and_modes() {
        let mut t = term();
        t.feed(b"original\x1b[?1049h\x1b[?1h\x1b[?2004hTUI")
            .unwrap();
        assert!(t.snapshot().alternate_screen);
        assert!(t.application_cursor());
        assert!(t.bracketed_paste());
        t.feed(b"\x1b[?1049l\x1b[?1l\x1b[?2004l").unwrap();
        assert!(t.snapshot().text().starts_with("original"));
        assert!(!t.snapshot().alternate_screen);
        assert!(!t.application_cursor());
        assert!(!t.bracketed_paste());
    }

    #[test]
    fn selection_text_copies_history_rows_with_wide_and_combining_cells() {
        let mut t = Terminal::new(Size::new(20, 4).unwrap(), 100).unwrap();
        t.feed("h0\r\nh1 中文e\u{301}\r\nh2   \r\nh3 wrap\r\nh4".as_bytes())
            .unwrap();
        // Content rows: 0 "h0", 1 "h1 中文e\u{301}", 2 "h2", 3 "h3 wrap",
        // 4 "h4"; the screen (4 rows) shows rows 1..4, row 0 is history.
        let frame = t.snapshot();
        assert_eq!((frame.history_lines, frame.display_offset), (1, 0));
        let text = |start: (u32, u16), end: (u32, u16)| {
            t.selection_text(
                TextPoint {
                    row: start.0,
                    column: start.1,
                },
                TextPoint {
                    row: end.0,
                    column: end.1,
                },
                frame.history_lines,
                frame.output_lines,
            )
        };
        // Rows scrolled out of the viewport are part of the copy.
        assert_eq!(
            text((0, 0), (4, 1)).unwrap(),
            "h0\nh1 中文e\u{301}\nh2\nh3 wrap\nh4"
        );
        // A wide glyph is one character: its lead cell copies the glyph, the
        // trailing spacer cell alone copies nothing, and starting inside the
        // glyph (a grid that changed under the frame) is refused.
        assert_eq!(text((1, 3), (1, 4)).unwrap(), "中");
        assert!(text((1, 4), (1, 4)).is_err());
        assert!(text((1, 4), (1, 6)).is_err());
        // The combining mark stays with its base cell ("中" "文" are cols
        // 3-4 and 5-6; "e" with its mark is col 7).
        assert_eq!(text((1, 5), (1, 6)).unwrap(), "文");
        assert_eq!(text((1, 7), (1, 7)).unwrap(), "e\u{301}");
        // An intermediate row is trimmed; the final row keeps its padding
        // unless the selection reaches the last column.
        assert_eq!(text((2, 0), (2, 3)).unwrap(), "h2  ");
        assert_eq!(text((1, 0), (2, 19)).unwrap(), "h1 中文e\u{301}\nh2");
        // Coordinates outside the retained content are skipped, never invented.
        assert_eq!(
            text((0, 1), (9, 1)).unwrap(),
            "0\nh1 中文e\u{301}\nh2\nh3 wrap\nh4"
        );
        assert!(text((3, 2), (1, 2)).is_err(), "reversed ranges are refused");
    }

    #[test]
    fn selection_text_follows_history_the_limit_dropped_since_the_frame() {
        let mut t = Terminal::new(Size::new(10, 2).unwrap(), 3).unwrap();
        t.feed(b"a\r\nb\r\nc\r\nd\r\ne\r\nf").unwrap();
        let frame = t.snapshot();
        assert_eq!((frame.history_lines, frame.output_lines), (3, 4));
        let text = |t: &Terminal, history: usize, output: u64| {
            t.selection_text(
                TextPoint { row: 0, column: 0 },
                TextPoint { row: 4, column: 0 },
                history,
                output,
            )
            .unwrap()
        };
        // Content rows at the frame: 0 "b", 1 "c", 2 "d", 3 "e", 4 "f".
        assert_eq!(
            text(&t, frame.history_lines, frame.output_lines),
            "b\nc\nd\ne\nf"
        );
        // Two more scrolls at the full limit drop the two oldest lines; the
        // frame's content rows now point two rows down.
        t.feed(b"\r\ng\r\nh").unwrap();
        assert_eq!(text(&t, frame.history_lines, frame.output_lines), "d\ne\nf");
        let now = t.snapshot();
        assert_eq!(
            text(&t, now.history_lines, now.output_lines),
            "d\ne\nf\ng\nh"
        );
    }

    #[test]
    fn scroll_anchor_does_not_follow_new_output_or_resize_lose_content() {
        let mut t = term();
        for i in 0..30 {
            t.feed(format!("line{i}\r\n").as_bytes()).unwrap();
        }
        t.scroll(10).unwrap();
        let before = t.snapshot();
        t.feed(b"new-output\r\n").unwrap();
        let after = t.snapshot();
        assert_eq!(before.text(), after.text());
        assert!(after.display_offset > before.display_offset);
        t.resize(Size::new(30, 8).unwrap()).unwrap();
        assert_eq!(t.snapshot().cells.len(), 240);
    }

    #[test]
    fn device_queries_and_kitty_stack_reply_to_remote() {
        let mut t = term();
        t.feed(b"\x1b[6n\x1b[>1u\x1b[?u\x1b[<u\x1b[?u").unwrap();
        let replies: Vec<_> = t
            .take_events()
            .into_iter()
            .filter_map(|e| match e {
                Event::PtyWrite(s) => Some(s),
                _ => None,
            })
            .collect();
        assert!(replies.iter().any(|s| s == "\x1b[1;1R"));
        assert!(replies.iter().any(|s| s == "\x1b[?1u"));
        assert!(replies.iter().any(|s| s == "\x1b[?0u"));
    }

    #[test]
    fn reconnect_resets_parser_and_modes_and_preserves_primary_and_alt_text() {
        let mut t = term();
        t.feed(b"primary\x1b[?1049h\x1b[>1u\x1b[?1h\x1b[?2004hfinal-TUI\x1b[")
            .unwrap();
        t.begin_new_generation();
        assert!(!t.snapshot().alternate_screen);
        assert!(!t.application_cursor());
        assert!(!t.bracketed_paste());
        t.feed(b"new-PTY\x1b[?u").unwrap();
        assert!(t.snapshot().text().starts_with("new-PTY"));
        let replies = t.take_events();
        assert!(
            replies
                .iter()
                .any(|e| matches!(e, Event::PtyWrite(s) if s == "\x1b[?0u"))
        );
        t.scroll(100).unwrap();
        let mut retained = t.snapshot().text();
        for _ in 0..20 {
            t.scroll(-1).unwrap();
            retained.push_str(&t.snapshot().text());
        }
        assert!(retained.contains("primary"));
        assert!(retained.contains("final-TUI"));
    }

    #[test]
    fn locked_pty_and_output_counter_preserve_history_anchor_at_retention_cap() {
        let mut term = Terminal::new(Size::new(20, 4).unwrap(), 10).unwrap();
        for i in 0..30 {
            term.feed(format!("{i:04}\r\n").as_bytes()).unwrap();
        }
        term.scroll(5).unwrap();
        let old = term.try_snapshot().unwrap();
        term.feed(b"next\r\n").unwrap();
        let next = term.try_snapshot().unwrap();
        assert_eq!(next.history_lines, old.history_lines);
        assert_eq!(next.display_offset, old.display_offset + 1);
        assert_eq!(next.output_lines, old.output_lines + 1);
        assert_eq!(&next.cells[..60], &old.cells[..60]);
        term.set_size_locked(true);
        term.resize(Size::new(11, 7).unwrap()).unwrap();
        assert_eq!(term.try_snapshot().unwrap().size, old.size);
        term.set_size_locked(false);
        term.resize(Size::new(11, 7).unwrap()).unwrap();
        assert_eq!(term.try_snapshot().unwrap().size.columns, 11);
        let before_alt = term.try_snapshot().unwrap().output_lines;
        term.feed(b"\x1b[?1049h").unwrap();
        for _ in 0..20 {
            term.feed(b"alt\r\n").unwrap();
        }
        term.feed(b"\x1b[?1049l").unwrap();
        assert_eq!(term.try_snapshot().unwrap().output_lines, before_alt);
    }

    #[test]
    fn full_redraw_in_one_batch_publishes_one_final_state() {
        // Agent CLIs redraw with CSI 2J + rewrite. When the clear and the
        // rewrite arrive in one SSH batch there must be exactly one revision
        // bump and no intermediate cleared snapshot (round-8 flicker guard).
        let mut t = term();
        t.feed(b"old header\r\nold line\r\n").unwrap();
        let before = t.content_revision();
        t.feed(b"\x1b[2J\x1b[Hnew header\r\nnew line\r\n").unwrap();
        let text = t.snapshot().text();
        assert!(text.contains("new header"));
        assert!(text.contains("new line"));
        assert!(
            !text.contains("old header"),
            "cleared content must not leak"
        );
        assert!(!text.contains("old line"));
        assert_eq!(t.content_revision(), before + 1);
    }

    #[test]
    fn split_redraw_without_sync_reports_each_true_state() {
        // Without DECSET 2026, a clear followed by the rewrite in a later
        // batch is two genuine remote states: the cleared frame is
        // protocol-true and each revision maps to the exact grid content.
        let mut t = term();
        t.feed(b"stable\r\n").unwrap();
        let cleared_revision;
        {
            t.feed(b"\x1b[2J\x1b[H").unwrap();
            let cleared = t.snapshot();
            cleared_revision = t.content_revision();
            assert!(!cleared.text().contains("stable"));
        }
        t.feed(b"rebuilt").unwrap();
        let rebuilt = t.snapshot();
        assert!(rebuilt.text().contains("rebuilt"));
        assert_eq!(t.content_revision(), cleared_revision + 1);
    }

    #[test]
    fn synchronized_output_flushes_on_end_or_timeout() {
        let mut t = term();
        t.feed(b"\x1b[?2026hbatched").unwrap();
        assert!(!t.snapshot().text().contains("batched"));
        let revision = t.content_revision();
        assert!(t.flush_expired_sync(Instant::now() + std::time::Duration::from_secs(1)));
        assert!(t.snapshot().text().contains("batched"));
        assert!(t.content_revision() > revision);
        t.feed(b"\x1b[?2026h-end\x1b[?2026l").unwrap();
        assert!(t.snapshot().text().contains("batched-end"));
    }

    #[test]
    fn frame_fingerprint_is_stable_and_sensitive() {
        let mut t = term();
        let a = t.frame_fingerprint();
        let b = t.frame_fingerprint();
        assert_eq!(a, b, "same state must produce the same fingerprint");
        t.feed(b"hello").unwrap();
        let c = t.frame_fingerprint();
        assert_ne!(a.rows, c.rows, "new output must change the row hash");
        // Only the touched row differs; the untouched rows keep their hash.
        assert_eq!(a.rows.len(), c.rows.len());
        let differing = a.rows.iter().zip(&c.rows).filter(|(x, y)| x != y).count();
        assert!(
            (1..=2).contains(&differing),
            "a 5-byte feed touches few rows"
        );
        // Colors change the row hash without changing the text.
        let before = t.frame_fingerprint();
        t.feed(b"\x1b[31mX\x1b[0m").unwrap();
        assert_ne!(before.rows, t.frame_fingerprint().rows);
        // Palette entries are part of the scalar hash.
        let base = t.frame_fingerprint();
        t.feed(b"\x1b]4;1;rgb:11/22/33\x1b\\").unwrap();
        assert_ne!(base.content, t.frame_fingerprint().content);
        // Hyperlinks change the row hash even with identical text.
        let plain = t.frame_fingerprint();
        t.feed(b"\r\x1b]8;;https://x.invalid\x1b\\same\x1b]8;;\x1b\\")
            .unwrap();
        assert_ne!(plain.rows, t.frame_fingerprint().rows);
    }

    #[test]
    fn tmux_client_keeps_the_private_proof_in_tmux_own_modes_only() {
        let nonce = "a".repeat(64);
        let packet = |prompt: u32, kind: &str| {
            format!("\x1b]777;hspterm;HSP1;{nonce};{prompt};{kind};0;0;\x1b\\")
        };
        let tmux_modes = b"\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1006h";
        let mut t = term();
        t.configure_integration(integration::Nonce::parse(nonce.clone()));
        // An ordinary shell: the alternate screen and mouse reporting are a
        // TUI's; the packet is dropped and the proof stays revoked.
        t.feed(tmux_modes).unwrap();
        t.feed(packet(1, "R").as_bytes()).unwrap();
        assert_eq!(t.integration_status(), "TerminalMode");
        assert!(t.integration_input().is_none());
        // A tmux client: those modes are tmux's own. The pane helper's
        // packet (carried through tmux passthrough) arms the proof and typed
        // input keeps it exact.
        t.set_tmux_client(true);
        t.feed(packet(2, "R").as_bytes()).unwrap();
        assert_eq!(t.integration_status(), "Ready");
        t.observe_integration_text(b"ls");
        assert_eq!(
            t.integration_input().map(|(_, text)| text.to_string()),
            Some("ls".to_owned())
        );
        // A program's keyboard protocol is independent of tmux and revokes.
        t.feed(b"\x1b[>1u").unwrap();
        assert_eq!(t.integration_status(), "TerminalMode");
        t.feed(b"\x1b[<u").unwrap();
        t.feed(packet(3, "R").as_bytes()).unwrap();
        assert_eq!(t.integration_status(), "Ready");
        // The helper's execution report still ends the proof inside tmux
        // before a pane program runs.
        t.feed(packet(3, "B").as_bytes()).unwrap();
        assert_eq!(t.integration_status(), "InputStateUnknown");
        // Back in a plain shell the modes mean a TUI again.
        t.feed(b"\x1b[?1049l\x1b[?1002l\x1b[?1000l\x1b[?1006l")
            .unwrap();
        t.set_tmux_client(false);
        t.feed(packet(4, "R").as_bytes()).unwrap();
        assert_eq!(t.integration_status(), "Ready");
        t.feed(b"\x1b[?1049h").unwrap();
        assert_eq!(t.integration_status(), "TerminalMode");
        // A new connection generation never inherits the tmux marker.
        t.begin_new_generation();
        assert!(!t.tmux_client());
    }
}
