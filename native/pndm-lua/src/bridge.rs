//! Opt-in localhost event bridge used by the `PndmBridge` Lua global and
//! `Mod.bridge`.
//!
//! The bridge is disabled unless `config/state.json` contains
//! `"localBridge": { "enabled": true, "port": 17321 }`.  When enabled it binds
//! strictly to `127.0.0.1` (never `0.0.0.0`) and speaks newline-delimited JSON:
//!
//! * game -> client: `{"type":"event","topic":"<topic>","data":<json>}`
//! * client -> game: `{"type":"message","topic":"<topic>","data":<json>}`
//!
//! All socket work is non-blocking and polled from the game thread by
//! `pndm_lua::pump_bridge()`.  Frames are capped at [`MAX_FRAME_BYTES`]; an
//! oversized or malformed client frame is answered with an error frame and the
//! connection is closed.
//!
//! # Bounded game-thread work
//!
//! Every live host/game thread owns one deterministic tick budget (units, not
//! wall time).  `pndm_lua::begin_tick()` resets the allowance once at the
//! start of a game-thread tick, before deferred/timer callbacks, `pump_net()`
//! and `pump_bridge()`.  Calls made outside a tick (including direct
//! `PndmBridge.poll()`/`emit()` and `Mod.bridge.poll()`/`emit()`) consume the
//! current epoch's remaining allowance without resetting it.
//!
//! Accept, read, framing, write and event fan-out are resumable round-robin
//! phases.  A bounded item is allowed atomically while the allowance is
//! positive (a 4 KiB read/write, one frame up to [`MAX_FRAME_BYTES`], one
//! bounded JSON frame); when the allowance reaches zero, work stays pending
//! for the next tick.  Budget deferral never increments `messagesDropped` or
//! `clientsRejected`, and `messagesDelivered` counts messages removed from
//! the native inbox rather than Lua handler invocations.

use std::collections::VecDeque;
use std::io::{ErrorKind, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use serde_json::Value as JsonValue;

/// Default loopback port when `localBridge.port` is omitted.
pub const DEFAULT_PORT: u16 = 17321;
/// Maximum JSON frame payload in bytes (not counting the newline).
pub const MAX_FRAME_BYTES: usize = 65_536;
/// Maximum `Mod.bridge` topic before the per-mod namespace is added.
pub const MAX_TOPIC_BYTES: usize = 128;
/// Maximum namespaced or low-level topic string in bytes.
pub const MAX_NAMESPACE_BYTES: usize = 192;
/// Maximum number of simultaneous loopback clients.
pub const MAX_CLIENTS: usize = 32;
/// Maximum queued incoming frames waiting for the Lua pump.
pub const MAX_PENDING_MESSAGES: usize = 1_024;
/// Maximum queued outgoing bytes per client before it is disconnected.
pub const MAX_OUTBOUND_BYTES_PER_CLIENT: usize = 256 * 1024;
/// Maximum bytes moved by one non-blocking read or write syscall.
pub const MAX_IO_BYTES: usize = 4_096;
/// Default weighted work allowance per game-thread tick.
pub const DEFAULT_TICK_BUDGET: u64 = 1_048_576;
/// Reason returned when explicit bridge work is denied at exhaustion.
pub const BUDGET_EXHAUSTED_REASON: &str =
    "local bridge work budget exhausted; retry on the next tick";

#[derive(Clone, Debug, PartialEq, Eq)]
struct BudgetState {
    limit: u64,
    remaining: u64,
    epoch: u64,
    ticks: u64,
    denials: u64,
    exhaustions: u64,
}

impl BudgetState {
    const fn new(limit: u64) -> Self {
        Self {
            limit,
            remaining: limit,
            epoch: 0,
            ticks: 0,
            denials: 0,
            exhaustions: 0,
        }
    }
}

thread_local! {
    static WORK_BUDGET: std::cell::RefCell<BudgetState> =
        const { std::cell::RefCell::new(BudgetState::new(DEFAULT_TICK_BUDGET)) };
}

/// Diagnostic snapshot of the calling thread's bridge work budget.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BridgeBudgetStatus {
    pub tick_epoch: u64,
    pub limit: u64,
    pub remaining: u64,
    pub ticks: u64,
    pub denials: u64,
    pub exhaustions: u64,
}

/// Reset the shared bridge work allowance once for a new game-thread tick.
///
/// Returns the new epoch number.  This is called before deferred/timer
/// callbacks, `pump_net()` and `pump_bridge()`; bridge calls made outside a
/// tick consume the current epoch without resetting it.
pub fn begin_tick() -> u64 {
    WORK_BUDGET.with(|cell| {
        let mut budget = cell.borrow_mut();
        budget.epoch = budget.epoch.saturating_add(1);
        budget.ticks = budget.ticks.saturating_add(1);
        budget.remaining = budget.limit;
        budget.epoch
    })
}

/// Set the per-tick allowance for this thread (diagnostics/tests).
///
/// The remaining allowance is reset to the new limit.  Production code keeps
/// [`DEFAULT_TICK_BUDGET`]; deterministic tests inject small limits here.
pub fn configure_budget_limit(limit: u64) {
    WORK_BUDGET.with(|cell| {
        let mut budget = cell.borrow_mut();
        budget.limit = limit.max(1);
        budget.remaining = budget.limit;
    });
}

/// Current configured per-tick allowance for this thread.
pub fn budget_limit() -> u64 {
    WORK_BUDGET.with(|cell| cell.borrow().limit)
}

/// Remaining weighted work allowance in the current epoch.
pub fn budget_remaining() -> u64 {
    WORK_BUDGET.with(|cell| cell.borrow().remaining)
}

/// Whether any positive allowance remains in the current epoch.
pub fn has_budget() -> bool {
    budget_remaining() > 0
}

/// Snapshot the budget counters for diagnostics.
pub fn budget_status() -> BridgeBudgetStatus {
    WORK_BUDGET.with(|cell| {
        let budget = cell.borrow();
        BridgeBudgetStatus {
            tick_epoch: budget.epoch,
            limit: budget.limit,
            remaining: budget.remaining,
            ticks: budget.ticks,
            denials: budget.denials,
            exhaustions: budget.exhaustions,
        }
    })
}

/// Gate one atomic bounded item against the shared allowance.
///
/// A positive allowance always permits the item (which may be larger than the
/// remaining units); the allowance then drops to zero so the next item is
/// deferred.  A zero allowance refuses the item and increments denials.
pub fn spend_work(units: u64) -> bool {
    WORK_BUDGET.with(|cell| {
        let mut budget = cell.borrow_mut();
        if budget.remaining == 0 {
            budget.denials = budget.denials.saturating_add(1);
            return false;
        }
        budget.remaining = budget.remaining.saturating_sub(units.max(1));
        if budget.remaining == 0 {
            budget.exhaustions = budget.exhaustions.saturating_add(1);
        }
        true
    })
}

/// Charge extra weighted work already permitted by a preceding `spend_work`.
pub fn charge_work(units: u64) {
    if units == 0 {
        return;
    }
    WORK_BUDGET.with(|cell| {
        let mut budget = cell.borrow_mut();
        if budget.remaining > 0 {
            budget.remaining = budget.remaining.saturating_sub(units);
            if budget.remaining == 0 {
                budget.exhaustions = budget.exhaustions.saturating_add(1);
            }
        }
    });
}

/// Diagnostic snapshot returned by `PndmBridge.status()`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BridgeStatus {
    pub available: bool,
    pub enabled: bool,
    pub listening: bool,
    pub address: Option<String>,
    pub port: Option<u16>,
    pub clients: usize,
    pub frames_received: u64,
    pub messages_received: u64,
    /// Incoming messages removed from the native inbox for Lua (not a count
    /// of Lua handler invocations).
    pub messages_delivered: u64,
    pub events_emitted: u64,
    pub event_frames_queued: u64,
    pub oversized_rejected: u64,
    pub invalid_rejected: u64,
    pub clients_rejected: u64,
    pub messages_dropped: u64,
    pub blank_frames: u64,
    pub framing_scanned_bytes: u64,
    pub json_parses: u64,
    pub json_encodes: u64,
    pub json_conversions: u64,
    pub accept_attempts: u64,
    pub accept_retries: u64,
    pub read_attempts: u64,
    pub read_retries: u64,
    pub read_bytes: u64,
    pub write_attempts: u64,
    pub write_retries: u64,
    pub write_bytes: u64,
    pub setup_failures: u64,
    pub messages_deferred: u64,
    pub poll_deferred: u64,
    pub event_frames_deferred: u64,
    pub tick_epoch: u64,
    pub budget_limit: u64,
    pub budget_remaining: u64,
    pub budget_ticks: u64,
    pub budget_denials: u64,
    pub budget_exhaustions: u64,
    pub reason: Option<String>,
}

/// One decoded client message delivered to Lua on the game thread.
#[derive(Clone, Debug, PartialEq)]
pub struct BridgeMessage {
    pub topic: String,
    pub data: JsonValue,
    pub client_id: u64,
    pub frame_bytes: usize,
}

/// Result of one game-thread bridge poll.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct BridgePollResult {
    pub messages: Vec<BridgeMessage>,
}

impl BridgePollResult {
    pub fn is_empty(&self) -> bool {
        self.messages.is_empty()
    }
}

/// Operations exposed to Lua as the `PndmBridge` table.
///
/// Implementations must never panic; failures are returned as `Err(reason)`.
/// Live socket work runs on the game thread through [`Bridge::poll`].
pub trait Bridge: Send + Sync + 'static {
    fn available(&self) -> Result<(), String>;
    fn status(&self) -> BridgeStatus;
    fn emit(&self, topic: &str, data_json: &str) -> Result<usize, String>;
    fn poll(&self) -> BridgePollResult;

    /// Fast-path hint for the game-thread pump.  Returning `false` lets the
    /// tick observer skip polling when the bridge is disabled and idle.
    fn has_active_work(&self) -> bool {
        false
    }
}

/// Process-local numeric identity for the calling OS thread.
///
/// Used by `PndmBridge.threadId()` so live probes can verify that bridge
/// message callbacks run on the game thread.
pub fn current_thread_id() -> u64 {
    static NEXT: AtomicU64 = AtomicU64::new(1);
    thread_local! {
        static THREAD: std::cell::Cell<u64> = const { std::cell::Cell::new(0) };
    }
    THREAD.with(|slot| {
        let mut id = slot.get();
        if id == 0 {
            id = NEXT.fetch_add(1, Ordering::Relaxed).max(1);
            slot.set(id);
        }
        id
    })
}

// ---------------------------------------------------------------------------
// Transport seam
// ---------------------------------------------------------------------------

trait BridgeStream: Send {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize>;
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize>;
    fn set_nonblocking(&self, nonblocking: bool) -> std::io::Result<()>;
    fn set_nodelay(&self, nodelay: bool) -> std::io::Result<()>;
    fn shutdown(&self) -> std::io::Result<()>;
}

trait BridgeListener: Send {
    fn accept(&self) -> std::io::Result<(Box<dyn BridgeStream>, SocketAddr)>;
    fn set_nonblocking(&self, nonblocking: bool) -> std::io::Result<()>;
    fn local_addr(&self) -> std::io::Result<SocketAddr>;
}

impl BridgeStream for TcpStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        Read::read(self, buf)
    }

    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        Write::write(self, buf)
    }

    fn set_nonblocking(&self, nonblocking: bool) -> std::io::Result<()> {
        TcpStream::set_nonblocking(self, nonblocking)
    }

    fn set_nodelay(&self, nodelay: bool) -> std::io::Result<()> {
        TcpStream::set_nodelay(self, nodelay)
    }

    fn shutdown(&self) -> std::io::Result<()> {
        TcpStream::shutdown(self, Shutdown::Both)
    }
}

impl BridgeListener for TcpListener {
    fn accept(&self) -> std::io::Result<(Box<dyn BridgeStream>, SocketAddr)> {
        TcpListener::accept(self).map(|(stream, addr)| (Box::new(stream) as Box<dyn BridgeStream>, addr))
    }

    fn set_nonblocking(&self, nonblocking: bool) -> std::io::Result<()> {
        TcpListener::set_nonblocking(self, nonblocking)
    }

    fn local_addr(&self) -> std::io::Result<SocketAddr> {
        TcpListener::local_addr(self)
    }
}

// ---------------------------------------------------------------------------
// Shared wire validation
// ---------------------------------------------------------------------------

fn validate_topic(topic: &str) -> Result<(), String> {
    if topic.is_empty() {
        return Err("topic must be non-empty".to_string());
    }
    if topic.len() > MAX_NAMESPACE_BYTES {
        return Err(format!(
            "topic exceeds maximum size ({MAX_NAMESPACE_BYTES} bytes)"
        ));
    }
    if topic
        .bytes()
        .any(|byte| byte == 0 || byte < 0x20 || byte == 0x7f)
    {
        return Err("topic cannot contain control characters".to_string());
    }
    Ok(())
}

fn truncate_text(text: &str, max_chars: usize) -> String {
    if text.chars().count() <= max_chars {
        return text.to_string();
    }
    let mut out = text.chars().take(max_chars.saturating_sub(3)).collect::<String>();
    out.push_str("...");
    out
}

fn error_line(message: &str) -> String {
    let value = serde_json::json!({
        "type": "error",
        "error": truncate_text(message, 240),
    });
    serde_json::to_string(&value)
        .unwrap_or_else(|_| "{\"type\":\"error\",\"error\":\"bridge error\"}".to_string())
}

/// Validate and encode one outgoing event frame.
///
/// Returns `(wire_line, compact_data_json)`.
fn format_event(topic: &str, data_json: &str) -> Result<(String, String), String> {
    validate_topic(topic)?;
    // Reject obviously oversized input before spending time in the parser.
    if data_json.len() > MAX_FRAME_BYTES {
        return Err(format!(
            "event frame exceeds maximum size ({MAX_FRAME_BYTES} bytes)"
        ));
    }
    let data: JsonValue = serde_json::from_str(data_json)
        .map_err(|err| format!("data is not valid JSON: {err}"))?;
    let canonical = serde_json::to_string(&data)
        .map_err(|err| format!("cannot encode data as JSON: {err}"))?;
    let topic_json = serde_json::to_string(topic)
        .map_err(|err| format!("cannot encode topic as JSON: {err}"))?;
    let line = format!(
        "{{\"type\":\"event\",\"topic\":{topic_json},\"data\":{canonical}}}"
    );
    if line.len() > MAX_FRAME_BYTES {
        return Err(format!(
            "event frame exceeds maximum size ({MAX_FRAME_BYTES} bytes)"
        ));
    }
    Ok((line, canonical))
}

fn parse_message_line(
    line: &str,
    client_id: u64,
    frame_bytes: usize,
) -> Result<BridgeMessage, String> {
    let value: JsonValue =
        serde_json::from_str(line).map_err(|err| format!("invalid JSON: {err}"))?;
    let object = value
        .as_object()
        .ok_or_else(|| "message frame must be a JSON object".to_string())?;
    match object.get("type").and_then(JsonValue::as_str) {
        Some("message") => {}
        Some(other) => return Err(format!("unsupported frame type '{other}'")),
        None => return Err("message frame is missing string 'type'".to_string()),
    }
    let topic = object
        .get("topic")
        .and_then(JsonValue::as_str)
        .ok_or_else(|| "message frame is missing string 'topic'".to_string())?;
    validate_topic(topic).map_err(|err| format!("invalid topic: {err}"))?;
    let data = object.get("data").cloned().unwrap_or(JsonValue::Null);
    Ok(BridgeMessage {
        topic: topic.to_string(),
        data,
        client_id,
        frame_bytes,
    })
}

pub(crate) fn json_value_cost(value: &JsonValue) -> u64 {
    match value {
        JsonValue::Null | JsonValue::Bool(_) | JsonValue::Number(_) => 1,
        JsonValue::String(text) => 1u64.saturating_add(text.len() as u64),
        JsonValue::Array(items) => items.iter().fold(1u64, |sum, item| {
            sum.saturating_add(json_value_cost(item))
        }),
        JsonValue::Object(entries) => entries.iter().fold(1u64, |sum, (key, item)| {
            sum.saturating_add(1)
                .saturating_add(key.len() as u64)
                .saturating_add(json_value_cost(item))
        }),
    }
}

// ---------------------------------------------------------------------------
// Live loopback server
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct Stats {
    frames_received: u64,
    messages_received: u64,
    messages_delivered: u64,
    events_emitted: u64,
    event_frames_queued: u64,
    oversized_rejected: u64,
    invalid_rejected: u64,
    clients_rejected: u64,
    messages_dropped: u64,
    blank_frames: u64,
    framing_scanned_bytes: u64,
    json_parses: u64,
    json_encodes: u64,
    json_conversions: u64,
    accept_attempts: u64,
    accept_retries: u64,
    read_attempts: u64,
    read_retries: u64,
    read_bytes: u64,
    write_attempts: u64,
    write_retries: u64,
    write_bytes: u64,
    setup_failures: u64,
    messages_deferred: u64,
    poll_deferred: u64,
    event_frames_deferred: u64,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Phase {
    Framing,
    Read,
    Write,
}

impl Phase {
    fn next(self) -> Self {
        match self {
            Phase::Framing => Phase::Read,
            Phase::Read => Phase::Write,
            Phase::Write => Phase::Framing,
        }
    }
}

struct Client {
    id: u64,
    stream: Box<dyn BridgeStream>,
    read_buf: Vec<u8>,
    /// Bytes from the front of `read_buf` already examined without finding a
    /// newline, so incremental chunks never rescan earlier bytes.
    scan_pos: usize,
    write_buf: Vec<u8>,
    read_closed: bool,
    close_after_flush: bool,
    phase: Phase,
}

impl Client {
    fn new(id: u64, stream: Box<dyn BridgeStream>) -> Self {
        Self {
            id,
            stream,
            read_buf: Vec::new(),
            scan_pos: 0,
            write_buf: Vec::new(),
            read_closed: false,
            close_after_flush: false,
            phase: Phase::Framing,
        }
    }
}

struct PendingEvent {
    line: Arc<Vec<u8>>,
    recipients: VecDeque<u64>,
    /// Highest remaining recipient count already reported as deferred, so a
    /// frame deferred across several zero-budget ticks is counted once.
    deferred_reported: u64,
}

struct ServerState {
    enabled: bool,
    listener: Option<Box<dyn BridgeListener>>,
    bound_addr: Option<SocketAddr>,
    port: Option<u16>,
    reason: Option<String>,
    clients: Vec<Client>,
    inbox: VecDeque<BridgeMessage>,
    pending_events: VecDeque<PendingEvent>,
    next_client_id: u64,
    stats: Stats,
    /// Round-robin cursor into `clients`; preserved across ticks so a busy
    /// client cannot pin the loop at client zero.
    rr_cursor: usize,
    /// Number of messages at the front of `inbox` already counted as deferred,
    /// so repeated zero-budget polls count each message only once.
    inbox_deferred_prefix: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Quantum {
    Progress,
    Idle,
    BudgetStop,
    Remove,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PhaseResult {
    Progress,
    Idle,
    Stop,
    Remove,
}

impl ServerState {
    fn accept_pending(&mut self) {
        loop {
            if self.listener.is_none() {
                break;
            }
            if !spend_work(1) {
                break;
            }
            self.stats.accept_attempts = self.stats.accept_attempts.saturating_add(1);
            let accepted = match self.listener.as_ref() {
                Some(listener) => listener.accept(),
                None => break,
            };
            let (stream, addr) = match accepted {
                Ok(pair) => pair,
                Err(err) if err.kind() == ErrorKind::WouldBlock => break,
                Err(err) if err.kind() == ErrorKind::Interrupted => {
                    self.stats.accept_retries = self.stats.accept_retries.saturating_add(1);
                    continue;
                }
                Err(_) => break,
            };
            if !addr.ip().is_loopback() {
                self.stats.clients_rejected = self.stats.clients_rejected.saturating_add(1);
                let _ = stream.shutdown();
                continue;
            }
            if self.clients.len() >= MAX_CLIENTS {
                self.stats.clients_rejected = self.stats.clients_rejected.saturating_add(1);
                let _ = stream.shutdown();
                continue;
            }
            if stream.set_nonblocking(true).is_err() {
                self.stats.setup_failures = self.stats.setup_failures.saturating_add(1);
                self.stats.clients_rejected = self.stats.clients_rejected.saturating_add(1);
                let _ = stream.shutdown();
                continue;
            }
            let _ = stream.set_nodelay(true);
            let id = self.next_client_id.max(1);
            self.next_client_id = id.saturating_add(1);
            self.clients.push(Client::new(id, stream));
        }
    }
}

fn reject_frame(client: &mut Client, stats: &mut Stats, message: &str, oversized: bool) {
    if oversized {
        stats.oversized_rejected = stats.oversized_rejected.saturating_add(1);
    } else {
        stats.invalid_rejected = stats.invalid_rejected.saturating_add(1);
    }
    let line = error_line(message);
    client.read_buf.clear();
    client.scan_pos = 0;
    client.write_buf.clear();
    if line.len().saturating_add(1) <= MAX_OUTBOUND_BYTES_PER_CLIENT {
        client.write_buf.extend_from_slice(line.as_bytes());
        client.write_buf.push(b'\n');
    }
    client.close_after_flush = true;
}

fn phase_framing(
    client: &mut Client,
    inbox: &mut VecDeque<BridgeMessage>,
    stats: &mut Stats,
) -> PhaseResult {
    if client.close_after_flush {
        return PhaseResult::Idle;
    }
    if client.read_buf.is_empty() {
        if client.read_closed {
            // All complete lines were drained; no newline is ever synthesized
            // for an incomplete tail.
            client.close_after_flush = true;
            return PhaseResult::Progress;
        }
        return PhaseResult::Idle;
    }
    if client.scan_pos >= client.read_buf.len() && !client.read_closed {
        // Every buffered byte was already examined and no newline appeared.
        return PhaseResult::Idle;
    }
    if !spend_work(1) {
        return PhaseResult::Stop;
    }
    let search_from = client.scan_pos.min(client.read_buf.len());
    let found = client.read_buf[search_from..]
        .iter()
        .position(|byte| *byte == b'\n')
        .map(|index| search_from + index);
    if let Some(position) = found {
        let scanned = position.saturating_sub(search_from).saturating_add(1);
        stats.framing_scanned_bytes = stats.framing_scanned_bytes.saturating_add(scanned as u64);
        charge_work(scanned as u64);
        let line_bytes: Vec<u8> = client.read_buf.drain(..=position).collect();
        client.scan_pos = 0;
        let without_newline = &line_bytes[..line_bytes.len().saturating_sub(1)];
        let content = if without_newline.last() == Some(&b'\r') {
            &without_newline[..without_newline.len().saturating_sub(1)]
        } else {
            without_newline
        };
        let content_len = content.len() as u64;
        charge_work(1u64.saturating_add(content_len));
        // The frame cap is enforced before blank classification for every
        // chunk boundary: whitespace-only frames over the cap are oversized.
        if content.len() > MAX_FRAME_BYTES {
            reject_frame(
                client,
                stats,
                &format!("frame exceeds maximum size ({MAX_FRAME_BYTES} bytes)"),
                true,
            );
            return PhaseResult::Progress;
        }
        if content.iter().all(|byte| byte.is_ascii_whitespace()) {
            stats.blank_frames = stats.blank_frames.saturating_add(1);
            return PhaseResult::Progress;
        }
        let line = match std::str::from_utf8(content) {
            Ok(line) => line,
            Err(_) => {
                reject_frame(client, stats, "frame is not valid UTF-8", false);
                return PhaseResult::Progress;
            }
        };
        stats.json_parses = stats.json_parses.saturating_add(1);
        match parse_message_line(line, client.id, content.len()) {
            Ok(message) => {
                stats.frames_received = stats.frames_received.saturating_add(1);
                stats.messages_received = stats.messages_received.saturating_add(1);
                if inbox.len() >= MAX_PENDING_MESSAGES {
                    // Capacity overflow is distinct from budget deferral.
                    stats.messages_dropped = stats.messages_dropped.saturating_add(1);
                } else {
                    inbox.push_back(message);
                }
            }
            Err(err) => {
                reject_frame(client, stats, &err, false);
            }
        }
        return PhaseResult::Progress;
    }
    let scanned = client.read_buf.len().saturating_sub(search_from);
    stats.framing_scanned_bytes = stats.framing_scanned_bytes.saturating_add(scanned as u64);
    charge_work(scanned as u64);
    client.scan_pos = client.read_buf.len();
    if client.read_buf.len() > MAX_FRAME_BYTES {
        let crlf_boundary = client.read_buf.len() == MAX_FRAME_BYTES + 1
            && client.read_buf.last() == Some(&b'\r');
        if !crlf_boundary {
            reject_frame(
                client,
                stats,
                &format!("frame exceeds maximum size ({MAX_FRAME_BYTES} bytes)"),
                true,
            );
            return PhaseResult::Progress;
        }
    }
    if client.read_closed {
        // EOF with an incomplete tail: discard it without synthesizing a
        // newline or rejecting an exact-cap trailing CR.
        client.read_buf.clear();
        client.scan_pos = 0;
        client.close_after_flush = true;
        return PhaseResult::Progress;
    }
    PhaseResult::Progress
}

fn phase_read(client: &mut Client, stats: &mut Stats) -> PhaseResult {
    if client.read_closed || client.close_after_flush {
        return PhaseResult::Idle;
    }
    // Buffered complete lines remain eligible without another socket read.
    let scan = client.scan_pos.min(client.read_buf.len());
    if client.read_buf[scan..].contains(&b'\n') {
        return PhaseResult::Idle;
    }
    if !spend_work(1) {
        return PhaseResult::Stop;
    }
    stats.read_attempts = stats.read_attempts.saturating_add(1);
    let mut temp = [0u8; MAX_IO_BYTES];
    match client.stream.read(&mut temp) {
        Ok(0) => {
            client.read_closed = true;
            PhaseResult::Progress
        }
        Ok(count) => {
            let count = count.min(MAX_IO_BYTES);
            client.read_buf.extend_from_slice(&temp[..count]);
            stats.read_bytes = stats.read_bytes.saturating_add(count as u64);
            charge_work(count as u64);
            PhaseResult::Progress
        }
        Err(err) if err.kind() == ErrorKind::WouldBlock => PhaseResult::Idle,
        Err(err) if err.kind() == ErrorKind::Interrupted => {
            stats.read_retries = stats.read_retries.saturating_add(1);
            PhaseResult::Progress
        }
        Err(_) => {
            client.read_buf.clear();
            client.scan_pos = 0;
            client.read_closed = true;
            client.close_after_flush = true;
            PhaseResult::Progress
        }
    }
}

fn phase_write(client: &mut Client, stats: &mut Stats) -> PhaseResult {
    if client.write_buf.is_empty() {
        if client.close_after_flush {
            return PhaseResult::Remove;
        }
        return PhaseResult::Idle;
    }
    if !spend_work(1) {
        return PhaseResult::Stop;
    }
    stats.write_attempts = stats.write_attempts.saturating_add(1);
    let end = client.write_buf.len().min(MAX_IO_BYTES);
    match client.stream.write(&client.write_buf[..end]) {
        Ok(0) => PhaseResult::Remove,
        Ok(count) => {
            let count = count.min(end);
            client.write_buf.drain(..count);
            stats.write_bytes = stats.write_bytes.saturating_add(count as u64);
            charge_work(count as u64);
            if client.write_buf.is_empty() && client.close_after_flush {
                PhaseResult::Remove
            } else {
                PhaseResult::Progress
            }
        }
        Err(err) if err.kind() == ErrorKind::WouldBlock => PhaseResult::Idle,
        Err(err) if err.kind() == ErrorKind::Interrupted => {
            stats.write_retries = stats.write_retries.saturating_add(1);
            PhaseResult::Progress
        }
        Err(_) => PhaseResult::Remove,
    }
}

fn service_client_quantum(
    client: &mut Client,
    inbox: &mut VecDeque<BridgeMessage>,
    stats: &mut Stats,
) -> Quantum {
    if client.close_after_flush && client.write_buf.is_empty() {
        return Quantum::Remove;
    }
    let start = client.phase;
    for offset in 0..3 {
        let phase = match offset {
            0 => start,
            1 => start.next(),
            _ => start.next().next(),
        };
        let result = match phase {
            Phase::Framing => phase_framing(client, inbox, stats),
            Phase::Read => phase_read(client, stats),
            Phase::Write => phase_write(client, stats),
        };
        match result {
            PhaseResult::Progress => {
                client.phase = phase.next();
                return Quantum::Progress;
            }
            PhaseResult::Idle => continue,
            PhaseResult::Stop => {
                client.phase = phase;
                return Quantum::BudgetStop;
            }
            PhaseResult::Remove => return Quantum::Remove,
        }
    }
    client.phase = start.next();
    Quantum::Idle
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum EventStep {
    Progress,
    Idle,
    Stop,
}

fn service_event_fanout_one(state: &mut ServerState) -> EventStep {
    loop {
        let Some(event) = state.pending_events.front_mut() else {
            return EventStep::Idle;
        };
        if event.recipients.is_empty() {
            state.pending_events.pop_front();
            return EventStep::Progress;
        }
        // One recipient frame is one bounded fan-out item.
        if !spend_work(1) {
            return EventStep::Stop;
        }
        let event = state.pending_events.front_mut().expect("front checked");
        let recipient = event.recipients.pop_front();
        let Some(recipient) = recipient else {
            continue;
        };
        let line = event.line.clone();
        let Some(client) = state
            .clients
            .iter_mut()
            .find(|client| client.id == recipient)
        else {
            // The peer disconnected after the event was accepted; it is not
            // retroactively delivered to a later peer with a different ID.
            continue;
        };
        if client.close_after_flush {
            continue;
        }
        if client
            .write_buf
            .len()
            .saturating_add(line.len())
            .saturating_add(1)
            > MAX_OUTBOUND_BYTES_PER_CLIENT
        {
            client.write_buf.clear();
            client.close_after_flush = true;
            state.stats.clients_rejected = state.stats.clients_rejected.saturating_add(1);
            continue;
        }
        charge_work(1u64.saturating_add(line.len() as u64));
        client.write_buf.extend_from_slice(&line);
        client.write_buf.push(b'\n');
        state.stats.event_frames_queued = state.stats.event_frames_queued.saturating_add(1);
        return EventStep::Progress;
    }
}

fn service_clients_loop(state: &mut ServerState) {
    loop {
        if !has_budget() {
            break;
        }
        let mut progressed = false;
        match service_event_fanout_one(state) {
            EventStep::Progress => progressed = true,
            EventStep::Idle => {}
            EventStep::Stop => break,
        }
        let total = state.clients.len();
        let mut visited = 0usize;
        while visited < total && !state.clients.is_empty() {
            if !has_budget() {
                break;
            }
            if state.rr_cursor >= state.clients.len() {
                state.rr_cursor = 0;
            }
            let index = state.rr_cursor;
            let outcome = {
                let client = &mut state.clients[index];
                service_client_quantum(client, &mut state.inbox, &mut state.stats)
            };
            visited += 1;
            match outcome {
                Quantum::Remove => {
                    let client = state.clients.remove(index);
                    let _ = client.stream.shutdown();
                    if state.clients.is_empty() || state.rr_cursor >= state.clients.len() {
                        state.rr_cursor = 0;
                    }
                    progressed = true;
                }
                Quantum::Progress => {
                    state.rr_cursor = (index + 1) % state.clients.len();
                    progressed = true;
                }
                Quantum::Idle => {
                    state.rr_cursor = (index + 1) % state.clients.len();
                }
                Quantum::BudgetStop => {
                    state.rr_cursor = index;
                    break;
                }
            }
        }
        if !has_budget() || !progressed {
            break;
        }
    }
}

fn record_event_deferral(state: &mut ServerState) {
    if has_budget() {
        return;
    }
    for pending in state.pending_events.iter_mut() {
        let remaining = pending.recipients.len() as u64;
        if remaining > pending.deferred_reported {
            let newly_deferred = remaining.saturating_sub(pending.deferred_reported);
            state.stats.event_frames_deferred = state
                .stats
                .event_frames_deferred
                .saturating_add(newly_deferred);
            pending.deferred_reported = remaining;
        }
    }
}

fn mark_inbox_deferred(state: &mut ServerState) {
    let pending = state.inbox.len();
    if pending > state.inbox_deferred_prefix {
        let newly_deferred = pending - state.inbox_deferred_prefix;
        state.stats.messages_deferred = state
            .stats
            .messages_deferred
            .saturating_add(newly_deferred as u64);
        state.inbox_deferred_prefix = pending;
    }
}

fn poll_state(state: &mut ServerState) -> BridgePollResult {
    if !has_budget() {
        // One poll call leaves pending inbox work deferred; each message is
        // counted as deferred only once while it remains pending. An empty
        // inbox is not a deferred poll even at zero allowance.
        if !state.inbox.is_empty() {
            state.stats.poll_deferred = state.stats.poll_deferred.saturating_add(1);
            mark_inbox_deferred(state);
        }
        record_event_deferral(state);
        return BridgePollResult::default();
    }
    let mut messages = Vec::new();
    let mut deferred = drain_inbox_budget(state, &mut messages);
    // Reap/read closed clients before accepting so a disconnect frees a slot
    // for a pending reconnect in the same poll.
    service_clients_loop(state);
    state.accept_pending();
    service_clients_loop(state);
    if drain_inbox_budget(state, &mut messages) {
        deferred = true;
    }
    if deferred {
        // Count one deferred poll call even if both inbox drains stopped at
        // the allowance boundary.
        state.stats.poll_deferred = state.stats.poll_deferred.saturating_add(1);
    }
    record_event_deferral(state);
    BridgePollResult { messages }
}

/// Drain bounded inbox messages.  Returns `true` when the allowance stopped
/// with messages still queued (newly deferred messages are marked once).
fn drain_inbox_budget(
    state: &mut ServerState,
    messages: &mut Vec<BridgeMessage>,
) -> bool {
    loop {
        if state.inbox.is_empty() {
            return false;
        }
        if !spend_work(1) {
            mark_inbox_deferred(state);
            return true;
        }
        let message = state.inbox.pop_front().expect("inbox checked");
        if state.inbox_deferred_prefix > 0 {
            state.inbox_deferred_prefix -= 1;
        }
        // One native inbox message is one bounded item; charge the Lua
        // conversion it will require before removing it from the inbox.
        let cost = 1u64.saturating_add(json_value_cost(&message.data));
        charge_work(cost);
        state.stats.messages_delivered = state.stats.messages_delivered.saturating_add(1);
        state.stats.json_conversions = state.stats.json_conversions.saturating_add(1);
        messages.push(message);
    }
}
fn emit_state(
    state: &mut ServerState,
    topic: &str,
    data_json: &str,
) -> Result<usize, String> {
    if !state.enabled {
        return Err(state
            .reason
            .clone()
            .unwrap_or_else(|| "local bridge is disabled".to_string()));
    }
    if state.listener.is_none() {
        return Err(state
            .reason
            .clone()
            .unwrap_or_else(|| "local bridge is not listening".to_string()));
    }
    if !spend_work(1) {
        return Err(BUDGET_EXHAUSTED_REASON.to_string());
    }
    let (line, _) = format_event(topic, data_json)?;
    state.stats.json_parses = state.stats.json_parses.saturating_add(1);
    state.stats.json_encodes = state.stats.json_encodes.saturating_add(1);
    charge_work(
        1u64.saturating_add(data_json.len() as u64)
            .saturating_add(line.len() as u64),
    );
    // Keep the documented emit_state accept-before-broadcast behaviour.  A
    // deferred accept is not retroactively sent this event because recipients
    // are captured after the bounded accept pass.
    state.accept_pending();
    let recipients: VecDeque<u64> = state
        .clients
        .iter()
        .filter(|client| !client.close_after_flush)
        .map(|client| client.id)
        .collect();
    state.stats.events_emitted = state.stats.events_emitted.saturating_add(1);
    if !recipients.is_empty() {
        state.pending_events.push_back(PendingEvent {
            line: Arc::new(line.into_bytes()),
            recipients,
            deferred_reported: 0,
        });
    }
    let before = state.stats.event_frames_queued;
    service_clients_loop(state);
    record_event_deferral(state);
    Ok(state.stats.event_frames_queued.saturating_sub(before) as usize)
}

fn status_of(state: &ServerState) -> BridgeStatus {
    let listening = state.listener.is_some();
    let budget = budget_status();
    BridgeStatus {
        available: state.enabled && listening,
        enabled: state.enabled,
        listening,
        address: state.bound_addr.map(|addr| addr.ip().to_string()),
        port: state.port,
        clients: state.clients.len(),
        frames_received: state.stats.frames_received,
        messages_received: state.stats.messages_received,
        messages_delivered: state.stats.messages_delivered,
        events_emitted: state.stats.events_emitted,
        event_frames_queued: state.stats.event_frames_queued,
        oversized_rejected: state.stats.oversized_rejected,
        invalid_rejected: state.stats.invalid_rejected,
        clients_rejected: state.stats.clients_rejected,
        messages_dropped: state.stats.messages_dropped,
        blank_frames: state.stats.blank_frames,
        framing_scanned_bytes: state.stats.framing_scanned_bytes,
        json_parses: state.stats.json_parses,
        json_encodes: state.stats.json_encodes,
        json_conversions: state.stats.json_conversions,
        accept_attempts: state.stats.accept_attempts,
        accept_retries: state.stats.accept_retries,
        read_attempts: state.stats.read_attempts,
        read_retries: state.stats.read_retries,
        read_bytes: state.stats.read_bytes,
        write_attempts: state.stats.write_attempts,
        write_retries: state.stats.write_retries,
        write_bytes: state.stats.write_bytes,
        setup_failures: state.stats.setup_failures,
        messages_deferred: state.stats.messages_deferred,
        poll_deferred: state.stats.poll_deferred,
        event_frames_deferred: state.stats.event_frames_deferred,
        tick_epoch: budget.tick_epoch,
        budget_limit: budget.limit,
        budget_remaining: budget.remaining,
        budget_ticks: budget.ticks,
        budget_denials: budget.denials,
        budget_exhaustions: budget.exhaustions,
        reason: state.reason.clone(),
    }
}

/// Live loopback server implementing [`Bridge`].
pub struct LocalBridge {
    state: Mutex<ServerState>,
}

impl LocalBridge {
    fn from_state(state: ServerState) -> Self {
        Self {
            state: Mutex::new(state),
        }
    }

    fn empty_state(reason: Option<String>, port: Option<u16>, setup_failures: u64) -> ServerState {
        let stats = Stats {
            setup_failures,
            ..Stats::default()
        };
        ServerState {
            enabled: true,
            listener: None,
            bound_addr: None,
            port,
            reason,
            clients: Vec::new(),
            inbox: VecDeque::new(),
            pending_events: VecDeque::new(),
            next_client_id: 1,
            stats,
            rr_cursor: 0,
            inbox_deferred_prefix: 0,
        }
    }

    fn from_listener(listener: Box<dyn BridgeListener>, port_hint: Option<u16>) -> Self {
        let bound = listener.local_addr().ok();
        let port = bound.map(|addr| addr.port()).or(port_hint);
        match listener.set_nonblocking(true) {
            Ok(()) => Self::from_state(ServerState {
                enabled: true,
                listener: Some(listener),
                bound_addr: bound,
                port,
                reason: None,
                clients: Vec::new(),
                inbox: VecDeque::new(),
                pending_events: VecDeque::new(),
                next_client_id: 1,
                stats: Stats::default(),
                rr_cursor: 0,
                inbox_deferred_prefix: 0,
            }),
            Err(err) => Self::from_state(Self::empty_state(
                Some(format!(
                    "cannot configure local bridge listener as non-blocking: {err}"
                )),
                port,
                1,
            )),
        }
    }

    fn lock(&self) -> MutexGuard<'_, ServerState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// A disabled bridge with a human-readable reason.
    pub fn disabled(reason: impl Into<String>) -> Self {
        Self::from_state(ServerState {
            enabled: false,
            listener: None,
            bound_addr: None,
            port: None,
            reason: Some(reason.into()),
            clients: Vec::new(),
            inbox: VecDeque::new(),
            pending_events: VecDeque::new(),
            next_client_id: 1,
            stats: Stats::default(),
            rr_cursor: 0,
            inbox_deferred_prefix: 0,
        })
    }

    /// Parse `config/state.json` text and opt in only when
    /// `localBridge.enabled` is the JSON boolean `true`.
    pub fn from_state_text(text: Option<&str>) -> Self {
        let Some(text) = text else {
            return Self::disabled(
                "config/state.json is missing; local bridge is disabled by default",
            );
        };
        let root: JsonValue = match serde_json::from_str(text) {
            Ok(value) => value,
            Err(err) => {
                return Self::disabled(format!(
                    "config/state.json is unreadable; local bridge is disabled: {err}"
                ))
            }
        };
        let Some(object) = root.as_object() else {
            return Self::disabled(
                "config/state.json is not an object; local bridge is disabled",
            );
        };
        let Some(local) = object.get("localBridge") else {
            return Self::disabled(
                "local bridge is disabled (config/state.json has no localBridge)",
            );
        };
        let Some(local) = local.as_object() else {
            return Self::disabled("localBridge must be an object; local bridge is disabled");
        };
        let enabled = matches!(local.get("enabled"), Some(JsonValue::Bool(true)));
        if !enabled {
            return Self::disabled("local bridge is disabled in config/state.json");
        }
        let port = match local.get("port") {
            None | Some(JsonValue::Null) => DEFAULT_PORT,
            Some(value) => match value.as_u64() {
                Some(port) if (1..=u64::from(u16::MAX)).contains(&port) => port as u16,
                _ => {
                    return Self::disabled(
                        "localBridge.port must be an integer between 1 and 65535; local bridge is disabled",
                    )
                }
            },
        };
        Self::bind_loopback(port)
    }

    /// Bind strictly to `127.0.0.1`.  `port = 0` asks the OS for an ephemeral
    /// loopback port (used by tests; config parsing rejects port 0).
    pub fn bind_loopback(port: u16) -> Self {
        let address = SocketAddr::from(([127, 0, 0, 1], port));
        match TcpListener::bind(address) {
            Ok(listener) => {
                let bound = listener.local_addr().ok();
                let actual_port = bound.map(|addr| addr.port()).unwrap_or(port);
                Self::from_listener(Box::new(listener), Some(actual_port))
            }
            Err(err) => Self::from_state(Self::empty_state(
                Some(format!(
                    "cannot bind local bridge to 127.0.0.1:{port}: {err}"
                )),
                Some(port),
                0,
            )),
        }
    }
}

impl Drop for LocalBridge {
    fn drop(&mut self) {
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        state.listener.take();
        for client in state.clients.drain(..) {
            let _ = client.stream.shutdown();
        }
        state.inbox.clear();
        state.pending_events.clear();
    }
}

impl Bridge for LocalBridge {
    fn available(&self) -> Result<(), String> {
        let state = self.lock();
        if !state.enabled {
            return Err(state
                .reason
                .clone()
                .unwrap_or_else(|| "local bridge is disabled".to_string()));
        }
        if state.listener.is_some() {
            Ok(())
        } else {
            Err(state
                .reason
                .clone()
                .unwrap_or_else(|| "local bridge is not listening".to_string()))
        }
    }

    fn status(&self) -> BridgeStatus {
        status_of(&self.lock())
    }

    fn emit(&self, topic: &str, data_json: &str) -> Result<usize, String> {
        emit_state(&mut self.lock(), topic, data_json)
    }

    fn poll(&self) -> BridgePollResult {
        poll_state(&mut self.lock())
    }

    fn has_active_work(&self) -> bool {
        let state = self.lock();
        state.listener.is_some()
            || !state.clients.is_empty()
            || !state.inbox.is_empty()
            || !state.pending_events.is_empty()
    }
}

// ---------------------------------------------------------------------------
// Unavailable and in-memory mock backends
// ---------------------------------------------------------------------------

/// Stand-in used when the host did not install a local bridge.
pub struct UnavailableBridge {
    reason: String,
}

impl Default for UnavailableBridge {
    fn default() -> Self {
        Self {
            reason: "local bridge is disabled or unavailable".to_string(),
        }
    }
}

impl UnavailableBridge {
    pub fn with_reason(reason: impl Into<String>) -> Self {
        Self {
            reason: reason.into(),
        }
    }
}

fn budget_fields(status: &mut BridgeStatus, budget: &BridgeBudgetStatus) {
    status.tick_epoch = budget.tick_epoch;
    status.budget_limit = budget.limit;
    status.budget_remaining = budget.remaining;
    status.budget_ticks = budget.ticks;
    status.budget_denials = budget.denials;
    status.budget_exhaustions = budget.exhaustions;
}

impl Bridge for UnavailableBridge {
    fn available(&self) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn status(&self) -> BridgeStatus {
        let mut status = BridgeStatus {
            enabled: false,
            reason: Some(self.reason.clone()),
            ..BridgeStatus::default()
        };
        budget_fields(&mut status, &budget_status());
        status
    }

    fn emit(&self, _topic: &str, _data_json: &str) -> Result<usize, String> {
        Err(self.reason.clone())
    }

    fn poll(&self) -> BridgePollResult {
        BridgePollResult::default()
    }
}

/// One event recorded by [`MockBridge`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MockBridgeEvent {
    pub topic: String,
    pub data_json: String,
    pub frame_bytes: usize,
}

struct MockState {
    enabled: bool,
    listening: bool,
    port: u16,
    address: String,
    clients: usize,
    failure: Option<String>,
    inbox: VecDeque<BridgeMessage>,
    emitted: Vec<MockBridgeEvent>,
    /// Recipient event frames accepted but not yet queued due to budget;
    /// `true` records that the frame was already counted as deferred.
    pending_event_frames: VecDeque<bool>,
    /// Number of inbox messages at the front already counted as deferred.
    inbox_deferred_prefix: usize,
    stats: Stats,
}

/// Recording in-memory fake for `pndm-lua` unit tests.
pub struct MockBridge {
    state: Mutex<MockState>,
}

impl Default for MockBridge {
    fn default() -> Self {
        Self::fresh()
    }
}

impl MockBridge {
    fn fresh() -> Self {
        Self {
            state: Mutex::new(MockState {
                enabled: true,
                listening: true,
                port: DEFAULT_PORT,
                address: "127.0.0.1".to_string(),
                clients: 0,
                failure: None,
                inbox: VecDeque::new(),
                emitted: Vec::new(),
                pending_event_frames: VecDeque::new(),
                inbox_deferred_prefix: 0,
                stats: Stats::default(),
            }),
        }
    }

    pub fn new() -> Arc<Self> {
        Arc::new(Self::fresh())
    }

    pub fn disabled(reason: impl Into<String>) -> Arc<Self> {
        let bridge = Self::fresh();
        {
            let mut state = bridge.lock();
            state.enabled = false;
            state.listening = false;
            state.failure = Some(reason.into());
        }
        Arc::new(bridge)
    }

    pub fn set_clients(&self, clients: usize) {
        self.lock().clients = clients;
    }

    pub fn set_failure(&self, reason: Option<String>) {
        let mut state = self.lock();
        state.failure = reason;
        state.listening = state.failure.is_none() && state.enabled;
    }

    pub fn push_message(
        &self,
        topic: impl Into<String>,
        data: JsonValue,
        client_id: u64,
        frame_bytes: usize,
    ) {
        let mut state = self.lock();
        state.stats.messages_received = state.stats.messages_received.saturating_add(1);
        if state.inbox.len() >= MAX_PENDING_MESSAGES {
            state.stats.messages_dropped = state.stats.messages_dropped.saturating_add(1);
            return;
        }
        state.inbox.push_back(BridgeMessage {
            topic: topic.into(),
            data,
            client_id,
            frame_bytes,
        });
    }

    pub fn emitted(&self) -> Vec<MockBridgeEvent> {
        self.lock().emitted.clone()
    }

    fn mark_mock_inbox_deferred(state: &mut MockState) {
        let pending = state.inbox.len();
        if pending > state.inbox_deferred_prefix {
            let newly_deferred = pending - state.inbox_deferred_prefix;
            state.stats.messages_deferred = state
                .stats
                .messages_deferred
                .saturating_add(newly_deferred as u64);
            state.inbox_deferred_prefix = pending;
        }
    }

    fn service_event_frames(state: &mut MockState) {
        while !state.pending_event_frames.is_empty() {
            if !spend_work(1) {
                for deferred in state.pending_event_frames.iter_mut() {
                    if !*deferred {
                        *deferred = true;
                        state.stats.event_frames_deferred =
                            state.stats.event_frames_deferred.saturating_add(1);
                    }
                }
                return;
            }
            state.pending_event_frames.pop_front();
            state.stats.event_frames_queued = state.stats.event_frames_queued.saturating_add(1);
        }
    }

    fn lock(&self) -> MutexGuard<'_, MockState> {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
    }
}

impl Bridge for MockBridge {
    fn available(&self) -> Result<(), String> {
        let state = self.lock();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if !state.enabled {
            return Err("local bridge is disabled".to_string());
        }
        if !state.listening {
            return Err("local bridge is not listening".to_string());
        }
        Ok(())
    }

    fn status(&self) -> BridgeStatus {
        let state = self.lock();
        let available = state.failure.is_none() && state.enabled && state.listening;
        let budget = budget_status();
        let mut status = BridgeStatus {
            available,
            enabled: state.enabled,
            listening: state.listening,
            address: state.listening.then(|| state.address.clone()),
            port: state.enabled.then_some(state.port),
            clients: state.clients,
            frames_received: state.stats.frames_received,
            messages_received: state.stats.messages_received,
            messages_delivered: state.stats.messages_delivered,
            events_emitted: state.stats.events_emitted,
            event_frames_queued: state.stats.event_frames_queued,
            oversized_rejected: state.stats.oversized_rejected,
            invalid_rejected: state.stats.invalid_rejected,
            clients_rejected: state.stats.clients_rejected,
            messages_dropped: state.stats.messages_dropped,
            blank_frames: state.stats.blank_frames,
            framing_scanned_bytes: state.stats.framing_scanned_bytes,
            json_parses: state.stats.json_parses,
            json_encodes: state.stats.json_encodes,
            json_conversions: state.stats.json_conversions,
            accept_attempts: state.stats.accept_attempts,
            accept_retries: state.stats.accept_retries,
            read_attempts: state.stats.read_attempts,
            read_retries: state.stats.read_retries,
            read_bytes: state.stats.read_bytes,
            write_attempts: state.stats.write_attempts,
            write_retries: state.stats.write_retries,
            write_bytes: state.stats.write_bytes,
            setup_failures: state.stats.setup_failures,
            messages_deferred: state.stats.messages_deferred,
            poll_deferred: state.stats.poll_deferred,
            event_frames_deferred: state.stats.event_frames_deferred,
            reason: state.failure.clone(),
            ..BridgeStatus::default()
        };
        budget_fields(&mut status, &budget);
        status
    }

    fn emit(&self, topic: &str, data_json: &str) -> Result<usize, String> {
        let mut state = self.lock();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if !state.enabled {
            return Err("local bridge is disabled".to_string());
        }
        if !state.listening {
            return Err("local bridge is not listening".to_string());
        }
        if !spend_work(1) {
            return Err(BUDGET_EXHAUSTED_REASON.to_string());
        }
        let (line, canonical) = format_event(topic, data_json)?;
        state.stats.json_parses = state.stats.json_parses.saturating_add(1);
        state.stats.json_encodes = state.stats.json_encodes.saturating_add(1);
        charge_work(
            1u64.saturating_add(data_json.len() as u64)
                .saturating_add(line.len() as u64),
        );
        state.emitted.push(MockBridgeEvent {
            topic: topic.to_string(),
            data_json: canonical,
            frame_bytes: line.len(),
        });
        for _ in 0..state.clients {
            state.pending_event_frames.push_back(false);
        }
        state.stats.events_emitted = state.stats.events_emitted.saturating_add(1);
        let before = state.stats.event_frames_queued;
        Self::service_event_frames(&mut state);
        Ok(state.stats.event_frames_queued.saturating_sub(before) as usize)
    }

    fn poll(&self) -> BridgePollResult {
        let mut state = self.lock();
        if !has_budget() {
            if !state.inbox.is_empty() {
                state.stats.poll_deferred = state.stats.poll_deferred.saturating_add(1);
                Self::mark_mock_inbox_deferred(&mut state);
            }
            return BridgePollResult::default();
        }
        Self::service_event_frames(&mut state);
        let mut messages = Vec::new();
        let mut deferred = false;
        loop {
            if state.inbox.is_empty() {
                break;
            }
            if !spend_work(1) {
                Self::mark_mock_inbox_deferred(&mut state);
                deferred = true;
                break;
            }
            let message = state.inbox.pop_front().expect("inbox checked");
            if state.inbox_deferred_prefix > 0 {
                state.inbox_deferred_prefix -= 1;
            }
            let cost = 1u64.saturating_add(json_value_cost(&message.data));
            charge_work(cost);
            state.stats.messages_delivered = state.stats.messages_delivered.saturating_add(1);
            state.stats.json_conversions = state.stats.json_conversions.saturating_add(1);
            messages.push(message);
        }
        if deferred {
            state.stats.poll_deferred = state.stats.poll_deferred.saturating_add(1);
        }
        BridgePollResult { messages }
    }

    fn has_active_work(&self) -> bool {
        let state = self.lock();
        !state.inbox.is_empty() || !state.pending_event_frames.is_empty()
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader};
    use std::time::{Duration, Instant};

    fn connect(port: u16) -> TcpStream {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            match TcpStream::connect(("127.0.0.1", port)) {
                Ok(stream) => {
                    stream
                        .set_read_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    stream
                        .set_write_timeout(Some(Duration::from_secs(2)))
                        .unwrap();
                    return stream;
                }
                Err(err) if Instant::now() < deadline => {
                    let _ = err;
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(err) => panic!("cannot connect to test bridge: {err}"),
            }
        }
    }

    fn poll_until(
        bridge: &LocalBridge,
        mut predicate: impl FnMut(&BridgeStatus, &BridgePollResult) -> bool,
    ) -> BridgePollResult {
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            let result = bridge.poll();
            let status = bridge.status();
            if predicate(&status, &result) {
                return result;
            }
            if Instant::now() >= deadline {
                panic!("timed out polling bridge, status={status:?}, result={result:?}");
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    fn read_line(reader: &mut BufReader<TcpStream>) -> String {
        let mut line = String::new();
        let count = reader.read_line(&mut line).expect("read bridge line");
        assert!(count > 0, "bridge closed before sending a line");
        line.trim_end_matches(['\r', '\n']).to_string()
    }

    #[test]
    fn disabled_by_default_and_rejects_non_opt_in_config() {
        for text in [
            None,
            Some(""),
            Some("[]"),
            Some("{}"),
            Some(r#"{"localBridge":{}}"#),
            Some(r#"{"localBridge":{"enabled":false,"port":17321}}"#),
            Some(r#"{"localBridge":{"enabled":"true","port":17321}}"#),
            Some(r#"{"localBridge":{"enabled":1,"port":17321}}"#),
            Some(r#"{"localBridge":{"enabled":true,"port":0}}"#),
            Some(r#"{"localBridge":{"enabled":true,"port":65536}}"#),
            Some(r#"{"localBridge":{"enabled":true,"port":"17321"}}"#),
            Some(r#"{"localBridge":{"enabled":true,"port":17321.5}}"#),
        ] {
            let bridge = LocalBridge::from_state_text(text);
            assert!(bridge.available().is_err(), "accepted config: {text:?}");
            let status = bridge.status();
            assert!(!status.enabled, "enabled config: {text:?}");
            assert!(!status.listening, "listening config: {text:?}");
            assert!(status.port.is_none(), "port config: {text:?}");
            assert!(bridge.emit("Mod:topic", "{}").is_err());
            assert!(bridge.poll().is_empty());
            assert!(!bridge.has_active_work());
        }
    }

    #[test]
    fn config_opt_in_binds_only_loopback() {
        let probe = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = probe.local_addr().unwrap().port();
        drop(probe);
        let text = format!(r#"{{"localBridge":{{"enabled":true,"port":{port}}}}}"#);
        let bridge = LocalBridge::from_state_text(Some(&text));
        assert_eq!(bridge.available(), Ok(()));
        let status = bridge.status();
        assert!(status.enabled);
        assert!(status.listening);
        assert_eq!(status.address.as_deref(), Some("127.0.0.1"));
        assert_eq!(status.port, Some(port));
        assert_eq!(
            bridge.lock().bound_addr.map(|addr| addr.ip().to_string()),
            Some("127.0.0.1".to_string())
        );
        let _client = connect(port);
    }

    #[test]
    fn bind_failure_fails_soft_without_a_listener() {
        let occupied = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = occupied.local_addr().unwrap().port();
        let text = format!(r#"{{"localBridge":{{"enabled":true,"port":{port}}}}}"#);
        let bridge = LocalBridge::from_state_text(Some(&text));
        let reason = bridge.available().unwrap_err();
        assert!(reason.contains("cannot bind"), "reason: {reason}");
        let status = bridge.status();
        assert!(status.enabled);
        assert!(!status.listening);
        assert!(!status.available);
        assert!(bridge.emit("Mod:topic", "{}").is_err());
    }

    #[test]
    fn emit_and_poll_round_trip_distinct_payloads() {
        let bridge = LocalBridge::bind_loopback(0);
        let port = bridge.status().port.unwrap();
        assert_ne!(port, 0);
        let client = connect(port);
        let mut reader = BufReader::new(client.try_clone().unwrap());

        // Two events with distinct structured payloads, emitted before the
        // first poll accepts the pending connection.
        assert_eq!(
            bridge
                .emit(
                    "BridgeMod:event",
                    r#"{"kind":"one","seq":1,"text":"server→client\nline2","nested":{"ok":true,"n":42}}"#,
                )
                .unwrap(),
            1
        );
        let first: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
        assert_eq!(first["type"], "event");
        assert_eq!(first["topic"], "BridgeMod:event");
        assert_eq!(first["data"]["kind"], "one");
        assert_eq!(first["data"]["seq"], 1);
        assert_eq!(first["data"]["text"], "server→client\nline2");
        assert_eq!(first["data"]["nested"]["ok"], true);
        assert_eq!(first["data"]["nested"]["n"], 42);

        assert_eq!(
            bridge
                .emit("BridgeMod:event", r#"{"kind":"two","seq":2,"only":"second"}"#)
                .unwrap(),
            1
        );
        let second: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
        assert_eq!(second["data"]["kind"], "two");
        assert_ne!(first["data"], second["data"]);

        let mut writer = client;
        // Zero messages, one message, two in one write, blank line, CRLF.
        writer
            .write_all(b"\n{\"type\":\"message\",\"topic\":\"BridgeMod:command\",\"data\":{\"kind\":\"one\",\"seq\":1}}\n")
            .unwrap();
        let result = poll_until(&bridge, |_, result| !result.is_empty());
        assert_eq!(result.messages.len(), 1);
        assert_eq!(result.messages[0].topic, "BridgeMod:command");
        assert_eq!(result.messages[0].data["kind"], "one");
        assert_eq!(result.messages[0].data["seq"], 1);
        assert!(result.messages[0].client_id >= 1);
        assert!(result.messages[0].frame_bytes > 0);

        writer
            .write_all(
                b"{\"type\":\"message\",\"topic\":\"BridgeMod:command\",\"data\":\"three\"}\r\n{\"type\":\"message\",\"topic\":\"BridgeMod:other\"}\n",
            )
            .unwrap();
        let result = poll_until(&bridge, |_, result| result.messages.len() >= 2);
        assert_eq!(result.messages.len(), 2);
        assert_eq!(result.messages[0].data, JsonValue::String("three".into()));
        assert_eq!(result.messages[1].topic, "BridgeMod:other");
        assert_eq!(result.messages[1].data, JsonValue::Null);

        // Re-polling with no new data returns nothing; statistics are measured.
        assert!(bridge.poll().is_empty());
        let status = bridge.status();
        assert_eq!(status.clients, 1);
        assert_eq!(status.messages_received, 3);
        assert_eq!(status.messages_delivered, 3);
        assert_eq!(status.events_emitted, 2);
        assert_eq!(status.event_frames_queued, 2);
        assert_eq!(status.oversized_rejected, 0);
        assert_eq!(status.invalid_rejected, 0);
    }

    #[test]
    fn malformed_frames_are_rejected_and_close_the_client() {
        let bridge = LocalBridge::bind_loopback(0);
        let port = bridge.status().port.unwrap();
        let client = connect(port);
        let mut writer = client.try_clone().unwrap();
        let mut reader = BufReader::new(client);

        writer
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":1}\nnot json\n")
            .unwrap();
        poll_until(&bridge, |status, _| {
            status.invalid_rejected >= 1 && status.clients == 0
        });
        assert_eq!(bridge.status().messages_received, 1);
        assert_eq!(bridge.status().messages_delivered, 1);

        let error: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
        assert_eq!(error["type"], "error");
        assert!(error["error"].as_str().unwrap().contains("invalid JSON"));
        let mut eof = String::new();
        assert_eq!(reader.read_line(&mut eof).unwrap(), 0);

        // Unsupported type, missing topic, empty topic and control characters
        // are also rejected cleanly.
        for frame in [
            "{\"type\":\"event\",\"topic\":\"Mod:cmd\"}\n",
            "{\"type\":\"message\"}\n",
            "{\"type\":\"message\",\"topic\":\"\"}\n",
            "{\"type\":\"message\",\"topic\":\"bad\\ntopic\"}\n",
        ] {
            let before = bridge.status();
            let client = connect(port);
            let mut writer = client.try_clone().unwrap();
            let mut reader = BufReader::new(client);
            writer.write_all(frame.as_bytes()).unwrap();
            poll_until(&bridge, |status, _| {
                status.invalid_rejected > before.invalid_rejected && status.clients == 0
            });
            let error: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
            assert_eq!(error["type"], "error");
            let mut eof = String::new();
            assert_eq!(reader.read_line(&mut eof).unwrap(), 0);
        }
    }

    #[test]
    fn oversized_incoming_frames_are_rejected_and_connection_survives() {
        let bridge = LocalBridge::bind_loopback(0);
        let port = bridge.status().port.unwrap();
        let mut client = connect(port);
        let payload = format!(
            "{{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":\"{}\"}}\n",
            "x".repeat(MAX_FRAME_BYTES + 64)
        );
        client.write_all(payload.as_bytes()).unwrap();
        poll_until(&bridge, |status, _| {
            status.oversized_rejected >= 1 && status.clients == 0
        });
        let mut reader = BufReader::new(client);
        let error: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
        assert_eq!(error["type"], "error");
        assert!(error["error"].as_str().unwrap().contains("maximum size"));
        let mut eof = String::new();
        assert_eq!(reader.read_line(&mut eof).unwrap(), 0);

        // Partial oversized frame without a newline is rejected on the same bound.
        let mut partial = connect(port);
        let before = bridge.status().oversized_rejected;
        partial
            .write_all(&vec![b'x'; MAX_FRAME_BYTES + 2])
            .unwrap();
        poll_until(&bridge, |status, _| {
            status.oversized_rejected > before && status.clients == 0
        });

        // Server still accepts a fresh local client after both rejections.
        let fresh = connect(port);
        let mut writer = fresh.try_clone().unwrap();
        writer
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":\"fresh\"}\n")
            .unwrap();
        let result = poll_until(&bridge, |_, result| !result.is_empty());
        assert_eq!(result.messages[0].data, "fresh");
    }

    #[test]
    fn emit_rejects_bad_topics_bad_json_and_oversized_events() {
        let bridge = LocalBridge::bind_loopback(0);
        let _client = connect(bridge.status().port.unwrap());
        for (topic, data) in [
            ("", "{}"),
            ("bad\ntopic", "{}"),
            ("Mod:topic", "not json"),
            ("Mod:topic", ""),
            (&"t".repeat(MAX_NAMESPACE_BYTES + 1), "{}"),
        ] {
            assert!(bridge.emit(topic, data).is_err(), "accepted {topic:?} {data:?}");
        }
        let huge = format!("\"{}\"", "x".repeat(MAX_FRAME_BYTES));
        assert!(bridge.emit("Mod:topic", &huge).is_err());
        assert_eq!(bridge.status().events_emitted, 0);

        // No client: emit is accepted and simply reaches zero clients.
        let idle = LocalBridge::bind_loopback(0);
        assert_eq!(idle.emit("Mod:topic", "{}").unwrap(), 0);
        assert_eq!(idle.status().events_emitted, 1);
    }

    #[test]
    fn client_cap_rejects_extra_clients_and_drop_releases_port() {
        let bridge = LocalBridge::bind_loopback(0);
        let port = bridge.status().port.unwrap();
        let mut clients = Vec::new();
        for _ in 0..MAX_CLIENTS {
            clients.push(connect(port));
        }
        let before = bridge.status().clients_rejected;
        let extra = connect(port);
        poll_until(&bridge, |status, _| {
            status.clients == MAX_CLIENTS && status.clients_rejected > before
        });
        let mut reader = BufReader::new(extra);
        // The extra connection is closed with no data.
        let mut line = String::new();
        assert_eq!(reader.read_line(&mut line).unwrap(), 0);
        drop(clients);

        // Dropping the bridge closes listener and connected clients and allows
        // an immediate loopback rebind on the same port.
        let live = connect(port);
        let mut reader = BufReader::new(live.try_clone().unwrap());
        let mut writer = live;
        writer
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":1}\n")
            .unwrap();
        poll_until(&bridge, |status, _| status.messages_received >= 1);
        drop(bridge);
        let mut eof = String::new();
        assert_eq!(reader.read_line(&mut eof).unwrap(), 0);
        assert!(TcpStream::connect(("127.0.0.1", port)).is_err());

        let rebound = LocalBridge::bind_loopback(port);
        assert_eq!(rebound.available(), Ok(()));
        let client = connect(port);
        let mut writer = client.try_clone().unwrap();
        let mut reader = BufReader::new(client);
        assert_eq!(rebound.emit("Mod:event", "{\"ok\":true}").unwrap(), 1);
        let event: JsonValue = serde_json::from_str(&read_line(&mut reader)).unwrap();
        assert_eq!(event["data"]["ok"], true);
        writer
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":2}\n")
            .unwrap();
        let result = poll_until(&rebound, |_, result| !result.is_empty());
        assert_eq!(result.messages[0].data, 2);
    }

    #[test]
    fn mock_and_unavailable_backends_fail_soft() {
        let unavailable = UnavailableBridge::default();
        assert!(unavailable.available().is_err());
        assert!(unavailable.emit("Mod:t", "{}").is_err());
        assert!(unavailable.poll().is_empty());

        let disabled = MockBridge::disabled("disabled for test");
        assert!(disabled.available().is_err());
        assert!(disabled.status().reason.is_some());
        assert!(disabled.emit("Mod:t", "{}").is_err());
        assert!(!disabled.has_active_work());

        let mock = MockBridge::new();
        assert_eq!(mock.available(), Ok(()));
        mock.set_clients(2);
        assert_eq!(
            mock.emit("Mod:t", r#"{"b":2,"a":1}"#).unwrap(),
            2
        );
        let emitted = mock.emitted();
        assert_eq!(emitted.len(), 1);
        assert_eq!(emitted[0].data_json, r#"{"a":1,"b":2}"#);
        mock.push_message("Mod:t", serde_json::json!({"ok": true}), 7, 10);
        assert!(mock.has_active_work());
        let result = mock.poll();
        assert_eq!(result.messages.len(), 1);
        assert_eq!(result.messages[0].client_id, 7);
        assert_eq!(mock.status().messages_delivered, 1);
    }

    // -----------------------------------------------------------------------
    // Deterministic scripted-transport tests (no sleeps, threads or real
    // socket timing) plus small-loopback peer regressions.
    // -----------------------------------------------------------------------

    use std::sync::Mutex as StdMutex;

    enum ScriptRead {
        Data(Vec<u8>),
        Err(ErrorKind),
        Eof,
    }

    enum ScriptWrite {
        Limit(usize),
        Err(ErrorKind),
        Zero,
    }

    enum ScriptAccept {
        Ok(Arc<StdMutex<ScriptStreamState>>, SocketAddr),
        Err(ErrorKind),
    }

    struct ScriptStreamState {
        reads: VecDeque<ScriptRead>,
        writes: VecDeque<ScriptWrite>,
        written: Vec<u8>,
        nonblocking_ok: bool,
        shutdowns: usize,
        read_calls: usize,
        write_calls: usize,
    }

    impl ScriptStreamState {
        fn new(nonblocking_ok: bool) -> Self {
            Self {
                reads: VecDeque::new(),
                writes: VecDeque::new(),
                written: Vec::new(),
                nonblocking_ok,
                shutdowns: 0,
                read_calls: 0,
                write_calls: 0,
            }
        }
    }

    struct ScriptListenerState {
        accepts: VecDeque<ScriptAccept>,
        nonblocking_ok: bool,
        addr: SocketAddr,
    }

    struct ScriptListener {
        state: Arc<StdMutex<ScriptListenerState>>,
    }

    struct ScriptStream {
        state: Arc<StdMutex<ScriptStreamState>>,
    }

    #[derive(Clone)]
    struct ScriptedServer {
        state: Arc<StdMutex<ScriptListenerState>>,
    }

    impl ScriptedServer {
        fn new() -> Self {
            Self::with_listener_nonblocking(true)
        }

        fn with_listener_nonblocking(nonblocking_ok: bool) -> Self {
            Self {
                state: Arc::new(StdMutex::new(ScriptListenerState {
                    accepts: VecDeque::new(),
                    nonblocking_ok,
                    addr: SocketAddr::from(([127, 0, 0, 1], 41_000)),
                })),
            }
        }

        fn queue_accept(&self, nonblocking_ok: bool, addr: SocketAddr) -> Arc<StdMutex<ScriptStreamState>> {
            let stream = Arc::new(StdMutex::new(ScriptStreamState::new(nonblocking_ok)));
            self.state
                .lock()
                .unwrap()
                .accepts
                .push_back(ScriptAccept::Ok(stream.clone(), addr));
            stream
        }

        fn queue_loopback(&self) -> Arc<StdMutex<ScriptStreamState>> {
            self.queue_accept(true, SocketAddr::from(([127, 0, 0, 1], 42_000)))
        }

        fn queue_err(&self, kind: ErrorKind) {
            self.state
                .lock()
                .unwrap()
                .accepts
                .push_back(ScriptAccept::Err(kind));
        }

        fn bridge(&self) -> LocalBridge {
            LocalBridge::from_listener(
                Box::new(ScriptListener {
                    state: self.state.clone(),
                }),
                None,
            )
        }
    }

    impl BridgeStream for ScriptStream {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            let mut state = self.state.lock().unwrap();
            state.read_calls += 1;
            match state.reads.pop_front() {
                None => Err(std::io::Error::new(ErrorKind::WouldBlock, "scripted would block")),
                Some(ScriptRead::Data(bytes)) => {
                    let take = bytes.len().min(buf.len());
                    buf[..take].copy_from_slice(&bytes[..take]);
                    if take < bytes.len() {
                        state.reads.push_front(ScriptRead::Data(bytes[take..].to_vec()));
                    }
                    Ok(take)
                }
                Some(ScriptRead::Err(kind)) => {
                    Err(std::io::Error::new(kind, "scripted read error"))
                }
                Some(ScriptRead::Eof) => Ok(0),
            }
        }

        fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
            let mut state = self.state.lock().unwrap();
            state.write_calls += 1;
            match state.writes.pop_front() {
                None => {
                    let take = buf.len();
                    state.written.extend_from_slice(&buf[..take]);
                    Ok(take)
                }
                Some(ScriptWrite::Limit(limit)) => {
                    let take = limit.min(buf.len());
                    state.written.extend_from_slice(&buf[..take]);
                    Ok(take)
                }
                Some(ScriptWrite::Err(kind)) => {
                    Err(std::io::Error::new(kind, "scripted write error"))
                }
                Some(ScriptWrite::Zero) => Ok(0),
            }
        }

        fn set_nonblocking(&self, _nonblocking: bool) -> std::io::Result<()> {
            if self.state.lock().unwrap().nonblocking_ok {
                Ok(())
            } else {
                Err(std::io::Error::other("scripted nonblocking failure"))
            }
        }

        fn set_nodelay(&self, _nodelay: bool) -> std::io::Result<()> {
            Ok(())
        }

        fn shutdown(&self) -> std::io::Result<()> {
            self.state.lock().unwrap().shutdowns += 1;
            Ok(())
        }
    }

    impl BridgeListener for ScriptListener {
        fn accept(&self) -> std::io::Result<(Box<dyn BridgeStream>, SocketAddr)> {
            let mut state = self.state.lock().unwrap();
            match state.accepts.pop_front() {
                None => Err(std::io::Error::new(
                    ErrorKind::WouldBlock,
                    "scripted accept would block",
                )),
                Some(ScriptAccept::Err(kind)) => {
                    Err(std::io::Error::new(kind, "scripted accept error"))
                }
                Some(ScriptAccept::Ok(stream, addr)) => Ok((
                    Box::new(ScriptStream { state: stream }) as Box<dyn BridgeStream>,
                    addr,
                )),
            }
        }

        fn set_nonblocking(&self, _nonblocking: bool) -> std::io::Result<()> {
            if self.state.lock().unwrap().nonblocking_ok {
                Ok(())
            } else {
                Err(std::io::Error::other("scripted listener nonblocking failure"))
            }
        }

        fn local_addr(&self) -> std::io::Result<SocketAddr> {
            Ok(self.state.lock().unwrap().addr)
        }
    }

    struct BudgetGuard {
        old_limit: u64,
        old_remaining: u64,
    }

    impl BudgetGuard {
        fn new(limit: u64) -> Self {
            let old_limit = budget_limit();
            let old_remaining = budget_remaining();
            configure_budget_limit(limit);
            begin_tick();
            Self {
                old_limit,
                old_remaining,
            }
        }

        fn reset(&self, limit: u64) {
            configure_budget_limit(limit);
            begin_tick();
        }
    }

    impl Drop for BudgetGuard {
        fn drop(&mut self) {
            super::WORK_BUDGET.with(|cell| {
                let mut budget = cell.borrow_mut();
                budget.limit = self.old_limit;
                budget.remaining = self.old_remaining;
            });
        }
    }

    fn push_line(stream: &Arc<StdMutex<ScriptStreamState>>, line: &str) {
        stream
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(line.as_bytes().to_vec()));
    }

    fn written(stream: &Arc<StdMutex<ScriptStreamState>>) -> Vec<u8> {
        stream.lock().unwrap().written.clone()
    }

    #[test]
    fn budget_requires_positive_allowance_and_resets_only_on_begin_tick() {
        let guard = BudgetGuard::new(2);
        assert_eq!(budget_limit(), 2);
        assert_eq!(budget_remaining(), 2);
        let epoch = budget_status().tick_epoch;
        assert!(spend_work(1));
        assert_eq!(budget_remaining(), 1);
        assert!(spend_work(1));
        assert_eq!(budget_remaining(), 0);
        let denials = budget_status().denials;
        assert!(!spend_work(1));
        assert_eq!(budget_status().denials, denials + 1);
        // Consumption outside a tick does not reset the current epoch.
        assert_eq!(budget_remaining(), 0);
        let next = begin_tick();
        assert_eq!(next, epoch + 1);
        assert_eq!(budget_remaining(), 2);
        assert!(spend_work(1));
        assert_eq!(budget_remaining(), 1);
        // Calling APIs without another begin_tick keeps the remaining allowance.
        guard.reset(3);
        let epoch = budget_status().tick_epoch;
        assert!(spend_work(2));
        assert_eq!(budget_remaining(), 1);
        assert_eq!(budget_status().tick_epoch, epoch);
    }

    #[test]
    fn scripted_accept_budget_bounds_retries_rejections_and_client_ids() {
        let server = ScriptedServer::new();
        for _ in 0..100 {
            server.queue_err(ErrorKind::Interrupted);
        }
        let first = server.queue_loopback();
        let non_loopback = server.queue_accept(true, SocketAddr::from(([192, 0, 2, 1], 42_000)));
        let bridge = server.bridge();
        let guard = BudgetGuard::new(4);
        let result = bridge.poll();
        assert!(result.is_empty());
        let status = bridge.status();
        assert_eq!(status.accept_attempts, 4);
        assert_eq!(status.accept_retries, 4);
        assert_eq!(status.clients, 0);
        assert_eq!(status.accept_retries, status.accept_attempts);

        guard.reset(200);
        push_line(&first, "{\"type\":\"message\",\"topic\":\"Mod:one\",\"data\":1}\n");
        let mut result = BridgePollResult::default();
        for _ in 0..200 {
            guard.reset(200);
            result = bridge.poll();
            if !result.is_empty() {
                break;
            }
        }
        assert_eq!(result.messages[0].client_id, 1);
        let status = bridge.status();
        assert_eq!(status.clients, 1);
        assert!(status.accept_retries >= 100);
        assert_eq!(status.clients_rejected, 1);
        assert_eq!(non_loopback.lock().unwrap().shutdowns, 1);

        // A later tick gets a distinct client id; IDs are not reused or swapped.
        let second = server.queue_loopback();
        push_line(&second, "{\"type\":\"message\",\"topic\":\"Mod:two\",\"data\":2}\n");
        guard.reset(1000);
        let mut result = BridgePollResult::default();
        for _ in 0..200 {
            guard.reset(1000);
            result = bridge.poll();
            if !result.is_empty() {
                break;
            }
        }
        assert_eq!(result.messages[0].client_id, 2);
        assert_eq!(bridge.status().clients, 2);
    }

    #[test]
    fn scripted_nonblocking_setup_failures_fail_soft_without_consuming_ids() {
        let bad_listener = ScriptedServer::with_listener_nonblocking(false);
        let bridge = bad_listener.bridge();
        let reason = bridge.available().unwrap_err();
        assert!(reason.contains("non-blocking"), "reason: {reason}");
        let status = bridge.status();
        assert!(!status.listening);
        assert_eq!(status.setup_failures, 1);
        assert_eq!(status.accept_attempts, 0);
        assert!(bridge.emit("Mod:event", "{}").is_err());

        let server = ScriptedServer::new();
        let bad_stream = server.queue_accept(false, SocketAddr::from(([127, 0, 0, 1], 42_000)));
        let guard = BudgetGuard::new(100);
        let bridge = server.bridge();
        assert!(bridge.poll().is_empty());
        let status = bridge.status();
        assert_eq!(status.clients, 0);
        assert_eq!(status.setup_failures, 1);
        assert_eq!(status.clients_rejected, 1);
        assert_eq!(bad_stream.lock().unwrap().shutdowns, 1);

        let good = server.queue_loopback();
        push_line(&good, "{\"type\":\"message\",\"topic\":\"Mod:cmd\",\"data\":1}\n");
        guard.reset(1000);
        let mut result = BridgePollResult::default();
        for _ in 0..200 {
            guard.reset(1000);
            result = bridge.poll();
            if !result.is_empty() {
                break;
            }
        }
        assert_eq!(result.messages[0].client_id, 1);
        assert_eq!(bridge.status().clients, 1);
    }

    #[test]
    fn scripted_buffered_lines_after_read_budget_exhaustion_need_no_new_read() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        let guard = BudgetGuard::new(1000);
        let bridge = server.bridge();
        assert!(bridge.poll().is_empty());
        assert_eq!(bridge.status().clients, 1);

        let frame = b"{\"type\":\"message\",\"topic\":\"Mod:buffered\",\"data\":7}\n";
        stream
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(frame.to_vec()));
        guard.reset(1);
        let result = bridge.poll();
        assert!(result.is_empty());
        let after_read = bridge.status();
        assert_eq!(after_read.read_bytes, frame.len() as u64);
        let read_calls_after_read = stream.lock().unwrap().read_calls;

        let mut delivered = Vec::new();
        for _ in 0..12 {
            guard.reset(1);
            let result = bridge.poll();
            delivered.extend(result.messages);
            if !delivered.is_empty() {
                break;
            }
        }
        assert_eq!(delivered.len(), 1);
        assert_eq!(delivered[0].topic, "Mod:buffered");
        assert_eq!(delivered[0].data, JsonValue::from(7));
        assert_eq!(bridge.status().read_bytes, frame.len() as u64);
        // The buffered complete line was framed and delivered without another
        // socket read attempt at all.
        assert_eq!(stream.lock().unwrap().read_calls, read_calls_after_read);
        assert_eq!(bridge.status().read_bytes, frame.len() as u64);
        assert_eq!(bridge.status().read_attempts, read_calls_after_read as u64);
        assert_eq!(bridge.status().messages_delivered, 1);
    }

    #[test]
    fn scripted_multiple_buffered_lines_after_one_read_need_no_more_reads() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        let mut data = Vec::new();
        for n in 0..2 {
            data.extend_from_slice(
                format!("{{\"type\":\"message\",\"topic\":\"Mod:buf\",\"data\":{n}}}\n")
                    .as_bytes(),
            );
        }
        stream
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(data));
        let bridge = server.bridge();
        let guard = BudgetGuard::new(1);
        let mut delivered = Vec::new();
        for _ in 0..200 {
            guard.reset(1);
            delivered.extend(bridge.poll().messages);
            if delivered.len() == 2 {
                break;
            }
        }
        assert_eq!(delivered.len(), 2);
        assert_eq!(delivered[0].data, JsonValue::from(0));
        assert_eq!(delivered[1].data, JsonValue::from(1));
        // Both complete buffered lines are drained without another read syscall.
        assert_eq!(stream.lock().unwrap().read_calls, 1);
        assert_eq!(bridge.status().read_attempts, 1);
        assert_eq!(bridge.status().read_bytes, 92);
    }

    #[test]
    fn scripted_eof_drains_complete_lines_and_never_synthesizes_a_tail() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        stream.lock().unwrap().reads.push_back(ScriptRead::Data(
            b"{\"type\":\"message\",\"topic\":\"Mod:one\",\"data\":1}\n{\"type\":\"message\",\"topic\":\"Mod:two\",\"data\":2}\npartial"
                .to_vec(),
        ));
        stream.lock().unwrap().reads.push_back(ScriptRead::Eof);
        let guard = BudgetGuard::new(1);
        let bridge = server.bridge();
        let mut delivered = Vec::new();
        for _ in 0..200 {
            guard.reset(1);
            let result = bridge.poll();
            delivered.extend(result.messages);
            if delivered.len() == 2 && bridge.status().clients == 0 {
                break;
            }
        }
        assert_eq!(delivered.len(), 2);
        assert_eq!(delivered[0].topic, "Mod:one");
        assert_eq!(delivered[1].topic, "Mod:two");
        let status = bridge.status();
        assert_eq!(status.clients, 0);
        assert_eq!(status.invalid_rejected, 0);
        assert_eq!(status.oversized_rejected, 0);
        assert_eq!(status.messages_received, 2);
        assert_eq!(stream.lock().unwrap().shutdowns, 1);
    }

    #[test]
    fn scripted_framing_whitespace_and_exact_cap_crlf_are_chunk_independent() {
        let server = ScriptedServer::new();
        let blank = server.queue_loopback();
        push_line(&blank, " \t \r\n");
        let oversized_ws = server.queue_loopback();
        let mut huge_ws = vec![b' '; MAX_FRAME_BYTES + 1];
        huge_ws.push(b'\n');
        oversized_ws
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(huge_ws));
        let partial_ws = server.queue_loopback();
        partial_ws
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(vec![b' '; MAX_FRAME_BYTES + 1]));
        let bridge = server.bridge();
        let guard = BudgetGuard::new(2_000_000);
        let result = bridge.poll();
        assert!(result.is_empty());
        // Drive large reads through bounded 4 KiB chunks.
        for _ in 0..200 {
            let _ = bridge.poll();
            let status = bridge.status();
            if status.oversized_rejected >= 2 && status.blank_frames >= 1 {
                break;
            }
            guard.reset(2_000_000);
        }
        let status = bridge.status();
        assert_eq!(status.blank_frames, 1, "status={status:?}");
        assert!(status.oversized_rejected >= 2, "status={status:?}");
        assert_eq!(status.frames_received, 0);

        // Exact-cap content plus trailing CR: neither accepted nor rejected
        // until the next byte or EOF.  Padding whitespace after JSON keeps
        // the frame valid while making its exact byte length MAX_FRAME_BYTES.
        let base = "{\"type\":\"message\",\"topic\":\"Mod:cap\",\"data\":1}";
        let pad = MAX_FRAME_BYTES - base.len();
        let mut content = base.to_string();
        content.push_str(&" ".repeat(pad));
        assert_eq!(content.len(), MAX_FRAME_BYTES);
        let cap = server.queue_loopback();
        cap.lock().unwrap().reads.push_back(ScriptRead::Data(
            [content.as_bytes(), b"\r"].concat(),
        ));
        let bridge2 = server.bridge();
        guard.reset(2_000_000);
        let result = bridge2.poll();
        assert!(result.is_empty());
        let status = bridge2.status();
        assert_eq!(status.invalid_rejected, 0);
        assert_eq!(status.oversized_rejected, 0);
        assert_eq!(status.messages_received, 0);
        cap.lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(b"\n".to_vec()));
        guard.reset(2_000_000);
        let mut result = BridgePollResult::default();
        for _ in 0..200 {
            guard.reset(2_000_000);
            result = bridge2.poll();
            if !result.is_empty() {
                break;
            }
        }
        assert_eq!(result.messages[0].topic, "Mod:cap");
        assert_eq!(result.messages[0].data, JsonValue::from(1));
        assert_eq!(bridge2.status().oversized_rejected, 0);
        assert_eq!(bridge2.status().invalid_rejected, 0);

        // Exact-cap content + CR followed by any other byte rejects.
        let split_reject = server.queue_loopback();
        split_reject
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data([content.as_bytes(), b"\r"].concat()));
        let bridge3 = server.bridge();
        guard.reset(2_000_000);
        assert!(bridge3.poll().is_empty());
        assert_eq!(bridge3.status().oversized_rejected, 0);
        split_reject
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(b"x".to_vec()));
        guard.reset(2_000_000);
        let _ = bridge3.poll();
        let status = bridge3.status();
        assert_eq!(status.oversized_rejected, 1);
        assert_eq!(status.messages_received, 0);
        let error: JsonValue =
            serde_json::from_slice(&written(&split_reject)).expect("error frame");
        assert_eq!(error["type"], "error");
        assert!(error["error"].as_str().unwrap().contains("maximum size"));
    }

    #[test]
    fn scripted_partial_writes_and_interrupted_retries_preserve_exact_prefix() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        {
            let mut state = stream.lock().unwrap();
            state.writes.push_back(ScriptWrite::Limit(3));
            state.writes.push_back(ScriptWrite::Err(ErrorKind::Interrupted));
            state.writes.push_back(ScriptWrite::Err(ErrorKind::WouldBlock));
            state.writes.push_back(ScriptWrite::Limit(2));
        }
        let bridge = server.bridge();
        let guard = BudgetGuard::new(10_000);
        let queued = bridge.emit("Mod:event", "{\"ok\":true}").unwrap();
        assert_eq!(queued, 1);
        let prefix = written(&stream);
        assert_eq!(prefix.len(), 3);
        let status = bridge.status();
        assert_eq!(status.write_retries, 1);
        assert_eq!(status.write_attempts, 3);
        assert_eq!(status.events_emitted, 1);

        // Next tick continues from the preserved prefix with no re-emit or
        // duplicate bytes.
        guard.reset(10_000);
        for _ in 0..20 {
            let _ = bridge.poll();
            let expected_len = "{\"type\":\"event\",\"topic\":\"Mod:event\",\"data\":{\"ok\":true}}\n".len();
            if written(&stream).len() == expected_len {
                break;
            }
            guard.reset(10_000);
        }
        let text = String::from_utf8(written(&stream)).unwrap();
        assert_eq!(
            text,
            "{\"type\":\"event\",\"topic\":\"Mod:event\",\"data\":{\"ok\":true}}\n"
        );
        assert_eq!(text.matches("\"type\":\"event\"").count(), 1);
        assert_eq!(bridge.status().events_emitted, 1);
    }

    #[test]
    fn scripted_event_fanout_budget_defers_recipients_and_preserves_fifo() {
        let server = ScriptedServer::new();
        let a = server.queue_loopback();
        let b = server.queue_loopback();
        let c = server.queue_loopback();
        let bridge = server.bridge();
        let guard = BudgetGuard::new(100_000);
        assert!(bridge.poll().is_empty());
        assert_eq!(bridge.status().clients, 3);

        // Exhaust the epoch before the broadcast.  The explicit emit must fail
        // before accepting/queueing anything.
        guard.reset(1);
        assert!(spend_work(1));
        let before = bridge.status();
        let reason = bridge.emit("Mod:event", "{\"n\":0}").unwrap_err();
        assert!(reason.contains("budget"), "reason: {reason}");
        let after = bridge.status();
        assert_eq!(after.events_emitted, before.events_emitted);
        assert_eq!(after.event_frames_queued, before.event_frames_queued);
        assert_eq!(after.clients_rejected, before.clients_rejected);

        // Positive allowance accepts the event even if fan-out is deferred.
        guard.reset(10);
        let _ = bridge.emit("Mod:event", "{\"n\":1}");
        let status = bridge.status();
        assert_eq!(status.events_emitted, before.events_emitted + 1);
        assert!(status.event_frames_deferred >= 1, "status={status:?}");
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);
        assert_eq!(status.clients, 3);

        // Drain over subsequent ticks without re-emitting; each peer gets the
        // event exactly once and in order.
        let guard2 = BudgetGuard::new(100_000);
        let _ = bridge.poll();
        let _ = bridge.emit("Mod:event", "{\"n\":2}");
        for _ in 0..20 {
            let _ = bridge.poll();
            if bridge.status().event_frames_queued >= 6 {
                break;
            }
            guard2.reset(100_000);
        }
        drop(guard2);
        drop(guard);
        for stream in [&a, &b, &c] {
            let text = String::from_utf8(written(stream)).unwrap();
            let lines: Vec<&str> = text.lines().collect();
            assert!(lines.len() >= 2, "lines: {text:?}");
            let first: JsonValue = serde_json::from_str(lines[0]).unwrap();
            let second: JsonValue = serde_json::from_str(lines[1]).unwrap();
            assert_eq!(first["data"]["n"], 1);
            assert_eq!(second["data"]["n"], 2);
        }
        let status = bridge.status();
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);
    }

    #[test]
    fn scripted_round_robin_avoids_starving_a_peer_and_keeps_ids_across_disconnect() {
        let server = ScriptedServer::new();
        let busy = server.queue_loopback();
        let slow = server.queue_loopback();
        let bridge = server.bridge();
        let guard = BudgetGuard::new(100_000);
        assert!(bridge.poll().is_empty());
        {
            let mut state = busy.lock().unwrap();
            for n in 0..8 {
                state.reads.push_back(ScriptRead::Data(
                    format!(
                        "{{\"type\":\"message\",\"topic\":\"Mod:busy\",\"data\":{n}}}\n"
                    )
                    .into_bytes(),
                ));
            }
        }
        push_line(
            &slow,
            "{\"type\":\"message\",\"topic\":\"Mod:slow\",\"data\":99}\n",
        );
        let mut saw_slow = false;
        for _ in 0..200 {
            guard.reset(4);
            let result = bridge.poll();
            if result.messages.iter().any(|m| m.topic == "Mod:slow") {
                saw_slow = true;
                break;
            }
        }
        assert!(saw_slow, "busy client starved the slow peer");
        // Busy client still has unread scripted work when the slow client wins.
        let still_busy = busy.lock().unwrap().reads.len();
        let received_when_slow = bridge.status().messages_received;
        assert!(still_busy > 0, "busy queue exhausted: {received_when_slow}");
        assert!(received_when_slow <= 2, "too many busy messages: {received_when_slow}");

        // Disconnect the busy client via write/read failure, then accept a new
        // peer: the survivor keeps its id and the new peer gets a fresh id.
        let before = bridge.status();
        busy.lock()
            .unwrap()
            .writes
            .push_back(ScriptWrite::Err(ErrorKind::BrokenPipe));
        let third = server.queue_loopback();
        push_line(
            &third,
            "{\"type\":\"message\",\"topic\":\"Mod:third\",\"data\":3}\n",
        );
        // Emit so the busy client's pending write fails and is removed.
        let _ = bridge.emit("Mod:event", "{\"n\":1}");
        let mut ids = Vec::new();
        for _ in 0..100 {
            guard.reset(100_000);
            let result = bridge.poll();
            for message in result.messages {
                if message.topic == "Mod:third" {
                    ids.push(message.client_id);
                }
            }
            if !ids.is_empty() {
                break;
            }
        }
        assert_eq!(ids, vec![3]);
        let status = bridge.status();
        assert!(status.clients >= 2);
        assert_eq!(status.clients_rejected, before.clients_rejected);
        assert_eq!(status.messages_dropped, 0);
    }

    #[test]
    fn scripted_poll_budget_defers_inbox_without_dropping_or_reordering() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        {
            let mut state = stream.lock().unwrap();
            let mut data = Vec::new();
            for n in 0..5 {
                data.extend_from_slice(
                    format!(
                        "{{\"type\":\"message\",\"topic\":\"Mod:poll\",\"data\":{n}}}\n"
                    )
                    .as_bytes(),
                );
            }
            state.reads.push_back(ScriptRead::Data(data));
        }
        let bridge = server.bridge();
        let guard = BudgetGuard::new(1);
        let mut delivered = Vec::new();
        for _ in 0..200 {
            guard.reset(1);
            let result = bridge.poll();
            delivered.extend(result.messages);
            if delivered.len() == 5 {
                break;
            }
        }
        assert_eq!(delivered.len(), 5);
        for (index, message) in delivered.iter().enumerate() {
            assert_eq!(message.data, JsonValue::from(index as u64));
        }
        let status = bridge.status();
        assert_eq!(status.messages_received, 5);
        assert_eq!(status.messages_delivered, 5);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);
        assert!(status.messages_deferred >= 1);
        assert!(status.poll_deferred >= 1);
        assert_eq!(status.json_parses, 5);
        assert!(status.json_conversions >= 5);
    }

    #[test]
    fn scripted_exact_cap_crlf_accepts_one_byte_chunks() {
        let base = "{\"type\":\"message\",\"topic\":\"Mod:cap\",\"data\":1}";
        let mut content = base.to_string();
        content.push_str(&" ".repeat(MAX_FRAME_BYTES - base.len()));
        let mut frame = content.into_bytes();
        frame.push(b'\r');
        frame.push(b'\n');
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        {
            let mut state = stream.lock().unwrap();
            for byte in &frame {
                state
                    .reads
                    .push_back(ScriptRead::Data(vec![*byte]));
            }
        }
        let bridge = server.bridge();
        let _guard = BudgetGuard::new(2_000_000);
        let mut delivered = Vec::new();
        for _ in 0..20 {
            let result = bridge.poll();
            delivered.extend(result.messages);
            if !delivered.is_empty() {
                break;
            }
            begin_tick();
        }
        assert_eq!(delivered.len(), 1);
        assert_eq!(delivered[0].topic, "Mod:cap");
        assert_eq!(delivered[0].data, JsonValue::from(1));
        let status = bridge.status();
        assert_eq!(status.oversized_rejected, 0);
        assert_eq!(status.invalid_rejected, 0);
        assert_eq!(status.blank_frames, 0);
        assert_eq!(status.read_bytes, frame.len() as u64);
    }

    #[test]
    fn mock_bridge_budget_defers_without_dropping_and_denies_emit() {
        let guard = BudgetGuard::new(1);
        let bridge = MockBridge::new();
        bridge.push_message("Mod:a", JsonValue::from(1), 4, 12);
        bridge.push_message("Mod:b", JsonValue::from(2), 4, 12);
        let first = bridge.poll();
        assert_eq!(first.messages.len(), 1);
        assert_eq!(bridge.status().messages_delivered, 1);
        assert!(bridge.status().messages_deferred >= 1);
        assert_eq!(bridge.status().messages_dropped, 0);
        assert!(bridge.status().poll_deferred >= 1);
        // Emit at exhaustion is denied before accepting anything.
        assert_eq!(bridge.status().budget_remaining, 0);
        let before = bridge.status().events_emitted;
        let reason = bridge.emit("Mod:event", "{\"n\":1}").unwrap_err();
        assert!(reason.contains("budget"), "reason: {reason}");
        assert_eq!(bridge.status().events_emitted, before);
        assert!(bridge.emitted().is_empty());
        assert_eq!(bridge.status().messages_dropped, 0);

        guard.reset(10_000);
        let second = bridge.poll();
        assert_eq!(second.messages.len(), 1);
        assert_eq!(second.messages[0].topic, "Mod:b");
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 2);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.events_emitted, 0);
        assert!(status.budget_ticks >= 2);
    }

    #[test]
    fn loopback_multi_client_progress_under_manual_ticks() {
        let bridge = LocalBridge::bind_loopback(0);
        let port = bridge.status().port.unwrap();
        let mut first = connect(port);
        let mut first_reader = BufReader::new(first.try_clone().unwrap());
        let mut second = connect(port);
        let mut second_reader = BufReader::new(second.try_clone().unwrap());
        let _guard = BudgetGuard::new(1_048_576);
        begin_tick();
        assert_eq!(bridge.emit("Mod:broadcast", "{\"n\":1}").unwrap(), 2);
        let event_one: JsonValue = serde_json::from_str(&read_line(&mut first_reader)).unwrap();
        let event_two: JsonValue = serde_json::from_str(&read_line(&mut second_reader)).unwrap();
        assert_eq!(event_one["data"]["n"], 1);
        assert_eq!(event_two["data"]["n"], 1);
        first
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:first\",\"data\":1}\r\n")
            .unwrap();
        second
            .write_all(b"{\"type\":\"message\",\"topic\":\"Mod:second\",\"data\":2}\n")
            .unwrap();
        let mut delivered = Vec::new();
        for _ in 0..200 {
            begin_tick();
            let result = bridge.poll();
            delivered.extend(result.messages);
            if delivered.len() == 2 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(delivered.len(), 2);
        assert_eq!(delivered[0].topic, "Mod:first");
        assert_eq!(delivered[1].topic, "Mod:second");
        assert_ne!(delivered[0].client_id, delivered[1].client_id);
        let status = bridge.status();
        assert_eq!(status.clients, 2);
        assert_eq!(status.clients_rejected, 0);
        assert_eq!(status.messages_dropped, 0);
        drop(first_reader);
        drop(second_reader);
        drop(first);
        drop(second);
        for _ in 0..200 {
            begin_tick();
            let _ = bridge.poll();
            if bridge.status().clients == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        assert_eq!(bridge.status().clients, 0);
    }

    #[test]
    fn scripted_exact_cap_cr_at_eof_is_ignored_without_reject_or_accept() {
        let base = "{\"type\":\"message\",\"topic\":\"Mod:eof\",\"data\":1}";
        let mut content = base.to_string();
        content.push_str(&" ".repeat(MAX_FRAME_BYTES - base.len()));
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        {
            let mut state = stream.lock().unwrap();
            state.reads.push_back(ScriptRead::Data([content.as_bytes(), b"\r"].concat()));
            state.reads.push_back(ScriptRead::Eof);
        }
        let bridge = server.bridge();
        let guard = BudgetGuard::new(2_000_000);
        let mut result = BridgePollResult::default();
        for _ in 0..40 {
            guard.reset(2_000_000);
            result = bridge.poll();
            if bridge.status().clients == 0 {
                break;
            }
        }
        assert!(result.is_empty());
        let status = bridge.status();
        assert_eq!(status.oversized_rejected, 0);
        assert_eq!(status.invalid_rejected, 0);
        assert_eq!(status.messages_received, 0);
        assert_eq!(status.clients, 0);
    }

    #[test]
    fn capacity_overflow_is_separate_from_budget_deferral() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        {
            let mut state = stream.lock().unwrap();
            for _ in 0..200 {
                state.writes.push_back(ScriptWrite::Err(ErrorKind::WouldBlock));
            }
        }
        let bridge = server.bridge();
        let _guard = BudgetGuard::new(2_000_000);
        assert!(bridge.poll().is_empty());
        // A single stalled client cannot absorb unbounded outgoing frames;
        // capacity overflow disconnects it without counting a budget denial
        // for an accepted event.
        let line = format!("{{\"pad\":\"{}\"}}", "x".repeat(60_000));
        let mut accepted = 0;
        for _ in 0..8 {
            if bridge.emit("Mod:big", &line).is_ok() {
                accepted += 1;
            }
            if bridge.status().clients == 0 {
                break;
            }
        }
        let status = bridge.status();
        assert!(accepted >= 1);
        assert_eq!(status.clients, 0);
        assert_eq!(status.clients_rejected, 1);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.events_emitted, accepted as u64);
        assert!(status.event_frames_deferred > 0 || status.event_frames_queued > 0);
    }

    #[test]
    fn scripted_read_interrupted_retries_and_write_zero_disconnects() {
        let server = ScriptedServer::new();
        let reader = server.queue_loopback();
        {
            let mut state = reader.lock().unwrap();
            state.reads.push_back(ScriptRead::Err(ErrorKind::Interrupted));
            state.reads.push_back(ScriptRead::Data(
                b"{\"type\":\"message\",\"topic\":\"Mod:retry\",\"data\":1}\n".to_vec(),
            ));
        }
        let writer = server.queue_loopback();
        writer.lock().unwrap().writes.push_back(ScriptWrite::Zero);
        let bridge = server.bridge();
        let guard = BudgetGuard::new(10_000);
        let mut delivered = Vec::new();
        for _ in 0..20 {
            guard.reset(10_000);
            delivered.extend(bridge.poll().messages);
            if !delivered.is_empty() {
                break;
            }
        }
        assert_eq!(delivered.len(), 1);
        assert_eq!(delivered[0].topic, "Mod:retry");
        let status = bridge.status();
        assert!(status.read_retries >= 1);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);

        // A zero-byte write removes the stalled client like an I/O failure.
        guard.reset(10_000);
        let _ = bridge.emit("Mod:zero", "{\"n\":1}");
        let status = bridge.status();
        assert!(status.write_attempts >= 1);
        // Writer with Ok(0) is removed; the reader client stays alive.
        assert_eq!(status.clients, 1);
        assert_eq!(status.messages_dropped, 0);
    }

    #[test]
    fn scripted_event_frame_deferral_counts_unique_recipients_only_once() {
        let server = ScriptedServer::new();
        let first = server.queue_loopback();
        let second = server.queue_loopback();
        let bridge = server.bridge();
        let guard = BudgetGuard::new(100_000);
        assert!(bridge.poll().is_empty());
        assert_eq!(bridge.status().clients, 2);

        guard.reset(1);
        assert!(bridge.emit("Mod:event", "{\"n\":1}").is_ok());
        let status = bridge.status();
        assert_eq!(status.events_emitted, 1);
        assert_eq!(status.event_frames_queued, 0);
        assert_eq!(status.event_frames_deferred, 2);

        // One recipient is queued as the next epoch's only item; the other
        // remaining recipient was already counted as deferred and must not be
        // counted again.
        guard.reset(1);
        let _ = bridge.poll();
        let status = bridge.status();
        assert_eq!(status.event_frames_queued, 1);
        assert_eq!(status.event_frames_deferred, 2);
        assert_eq!(status.messages_dropped, 0);

        guard.reset(1);
        let _ = bridge.poll();
        let status = bridge.status();
        assert_eq!(status.event_frames_queued, 2);
        assert_eq!(status.event_frames_deferred, 2);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);

        // Flush the queued frames; no deferred recounting occurs.
        guard.reset(100_000);
        let _ = bridge.poll();
        for stream in [&first, &second] {
            let text = String::from_utf8(written(stream)).unwrap();
            assert_eq!(text.matches("\"type\":\"event\"").count(), 1);
        }
    }

    #[test]
    fn scripted_poll_deferral_counters_are_exact_for_one_poll_and_zero_budget() {
        let inbox: VecDeque<BridgeMessage> = (0..5)
            .map(|n| BridgeMessage {
                topic: "Mod:exact".to_string(),
                data: JsonValue::from(n),
                client_id: 7,
                frame_bytes: 20,
            })
            .collect();
        let state = ServerState {
            enabled: true,
            listener: None,
            bound_addr: None,
            port: None,
            reason: None,
            clients: Vec::new(),
            inbox,
            pending_events: VecDeque::new(),
            next_client_id: 1,
            stats: Stats {
                messages_received: 5,
                ..Stats::default()
            },
            rr_cursor: 0,
            inbox_deferred_prefix: 0,
        };
        let bridge = LocalBridge::from_state(state);
        let guard = BudgetGuard::new(1);
        let first = bridge.poll();
        assert_eq!(first.messages.len(), 1);
        assert_eq!(first.messages[0].data, JsonValue::from(0));
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 1);
        assert_eq!(status.messages_deferred, 4);
        assert_eq!(status.poll_deferred, 1);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);

        // A zero-budget poll is one accounted deferred poll call, but the same
        // four messages are already counted and must not be re-counted.
        let empty = bridge.poll();
        assert!(empty.is_empty());
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 1);
        assert_eq!(status.messages_deferred, 4);
        assert_eq!(status.poll_deferred, 2);
        assert_eq!(status.messages_dropped, 0);

        // Another poll with a fresh one-unit epoch returns one more message;
        // the unique deferred count still stays four.
        guard.reset(1);
        let second = bridge.poll();
        assert_eq!(second.messages.len(), 1);
        assert_eq!(second.messages[0].data, JsonValue::from(1));
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 2);
        assert_eq!(status.messages_deferred, 4);
        assert_eq!(status.poll_deferred, 3);

        // Remaining messages drain in FIFO order, once each, with no drop.
        guard.reset(10_000);
        let rest = bridge.poll();
        assert_eq!(rest.messages.len(), 3);
        let values: Vec<u64> = rest
            .messages
            .iter()
            .map(|message| message.data.as_u64().unwrap())
            .collect();
        assert_eq!(values, vec![2, 3, 4]);
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 5);
        assert_eq!(status.messages_deferred, 4);
        assert_eq!(status.poll_deferred, 3);
        assert_eq!(status.messages_dropped, 0);
        assert!(bridge.poll().is_empty());
        assert_eq!(bridge.status().messages_deferred, 4);
    }

    #[test]
    fn zero_budget_empty_poll_does_not_count_deferred_polls() {
        let guard = BudgetGuard::new(1);
        assert!(spend_work(1));
        let mock = MockBridge::new();
        assert!(mock.poll().is_empty());
        let status = mock.status();
        assert_eq!(status.poll_deferred, 0);
        assert_eq!(status.messages_deferred, 0);

        let bridge = LocalBridge::bind_loopback(0);
        assert!(bridge.poll().is_empty());
        let status = bridge.status();
        assert_eq!(status.poll_deferred, 0);
        assert_eq!(status.messages_deferred, 0);

        mock.push_message("Mod:empty", JsonValue::from(1), 1, 10);
        assert!(mock.poll().is_empty());
        let status = mock.status();
        assert_eq!(status.poll_deferred, 1);
        assert_eq!(status.messages_deferred, 1);
        let _ = guard;
    }

    #[test]
    fn scripted_second_drain_marks_newly_framed_message_once_per_poll() {
        let server = ScriptedServer::new();
        let stream = server.queue_loopback();
        let bridge = server.bridge();
        let guard = BudgetGuard::new(1000);
        assert!(bridge.poll().is_empty());
        assert_eq!(bridge.status().clients, 1);

        let line = b"{\"type\":\"message\",\"topic\":\"M:x\",\"data\":1}\n";
        stream
            .lock()
            .unwrap()
            .reads
            .push_back(ScriptRead::Data(line.to_vec()));
        // Read spend+bytes leaves exactly one unit for the framing gate.
        guard.reset(line.len() as u64 + 2);
        // The first drain sees an empty inbox; service loops carry the one line
        // into the inbox, and the second drain stops at the allowance boundary.
        let result = bridge.poll();
        assert!(result.is_empty());
        let status = bridge.status();
        assert_eq!(status.messages_received, 1);
        assert_eq!(status.messages_delivered, 0);
        assert_eq!(status.messages_deferred, 1);
        assert_eq!(status.poll_deferred, 1);
        assert_eq!(status.messages_dropped, 0);

        // The next poll delivers the deferred message without recounting it.
        guard.reset(1000);
        let result = bridge.poll();
        assert_eq!(result.messages.len(), 1);
        assert_eq!(result.messages[0].topic, "M:x");
        let status = bridge.status();
        assert_eq!(status.messages_delivered, 1);
        assert_eq!(status.messages_deferred, 1);
        assert_eq!(status.poll_deferred, 1);
        assert_eq!(status.messages_dropped, 0);
        assert_eq!(status.clients_rejected, 0);
    }
}
