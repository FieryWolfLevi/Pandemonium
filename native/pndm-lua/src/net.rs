//! Native Steamworks networking bridge used by the `PndmNet` Lua global and `Mod.net`.
//!
//! The live implementation (`pndm-net`) attaches dynamically to the game's
//! already-initialized `steam_api64.dll` behind [`Net`].  The loader supplies
//! it through [`crate::services::Services::net`]; unit tests use [`MockNet`],
//! and hosts without networking get [`UnavailableNet`] so the global always
//! exists and fails soft.

use std::collections::{BTreeMap, VecDeque};
use std::sync::{Arc, Mutex};

/// Hard wire payload cap (64 KiB user payload + 256 bytes framing headroom).
/// Well below Valve's `k_cbMaxSteamNetworkingSocketsMessageSizeSend` (512 KiB).
pub const MAX_WIRE_PAYLOAD_BYTES: usize = 65_536 + 256;

/// Maximum Steam lobby metadata key length in bytes.
pub const MAX_LOBBY_DATA_KEY_BYTES: usize = 255;

/// Maximum Steam lobby metadata value length in bytes.
pub const MAX_LOBBY_DATA_VAL_BYTES: usize = 8_192;

/// Minimum and maximum lobby member counts accepted by Steamworks.
pub const MIN_LOBBY_MEMBERS: u32 = 2;
pub const MAX_LOBBY_MEMBERS: u32 = 250;

/// Steamworks `ELobbyType` values.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum LobbyType {
    Private = 0,
    #[default]
    FriendsOnly = 1,
    Public = 2,
    Invisible = 3,
}

impl LobbyType {
    pub fn as_i32(self) -> i32 {
        self as i32
    }

    pub fn as_str(self) -> &'static str {
        match self {
            LobbyType::Private => "private",
            LobbyType::FriendsOnly => "friends",
            LobbyType::Public => "public",
            LobbyType::Invisible => "invisible",
        }
    }

    pub fn parse(value: &str) -> Option<Self> {
        match value.trim().to_ascii_lowercase().as_str() {
            "private" => Some(LobbyType::Private),
            "friends" | "friends_only" | "friendsonly" => Some(LobbyType::FriendsOnly),
            "public" => Some(LobbyType::Public),
            "invisible" => Some(LobbyType::Invisible),
            _ => None,
        }
    }
}

/// Options accepted by [`Net::create_lobby`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CreateLobbyOptions {
    pub lobby_type: LobbyType,
    pub max_members: u32,
}

impl Default for CreateLobbyOptions {
    fn default() -> Self {
        Self {
            lobby_type: LobbyType::FriendsOnly,
            max_members: 4,
        }
    }
}

/// Options accepted by [`Net::send`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SendOptions {
    pub reliable: bool,
    pub no_nagle: bool,
    pub no_delay: bool,
}

impl Default for SendOptions {
    fn default() -> Self {
        Self {
            reliable: true,
            no_nagle: false,
            no_delay: false,
        }
    }
}

/// One member in a Steam lobby.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LobbyMember {
    pub id: u64,
    pub name: String,
    pub is_owner: bool,
    pub is_local: bool,
}

/// Diagnostic snapshot returned by `PndmNet.status()`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NetStatus {
    pub available: bool,
    pub reason: Option<String>,
    pub dll_loaded: bool,
    pub pipe_active: bool,
    pub logged_on: bool,
    pub steam_id: Option<u64>,
    pub persona_name: Option<String>,
    pub app_id: Option<u32>,
    pub lobby_id: Option<u64>,
    pub overlay_enabled: bool,
    pub relay_status: Option<i32>,
}

/// Lobby and session lifecycle events produced by [`Net::poll`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NetEvent {
    LobbyCreated {
        ok: bool,
        lobby_id: Option<u64>,
        owner_id: Option<u64>,
        result: i32,
        reason: Option<String>,
    },
    LobbyJoined {
        ok: bool,
        lobby_id: Option<u64>,
        owner_id: Option<u64>,
        locked: bool,
        response: u32,
        reason: Option<String>,
    },
    MemberJoined {
        lobby_id: u64,
        member_id: u64,
        name: String,
    },
    MemberLeft {
        lobby_id: u64,
        member_id: u64,
        name: String,
    },
    LobbyDataUpdated {
        lobby_id: u64,
        key: Option<String>,
        value: Option<String>,
    },
    SessionFailed {
        peer_id: u64,
        reason: String,
    },
}

/// One received P2P packet produced by [`Net::poll`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NetMessage {
    pub peer_id: u64,
    pub channel: i32,
    pub payload: Vec<u8>,
    pub reliable: bool,
    pub received_usec: i64,
}

/// Result of one game-thread poll step.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PollResult {
    pub events: Vec<NetEvent>,
    pub messages: Vec<NetMessage>,
}

impl PollResult {
    pub fn is_empty(&self) -> bool {
        self.events.is_empty() && self.messages.is_empty()
    }
}

/// Operations exposed to Lua as the `PndmNet` table.
///
/// Implementations must never panic; failures are returned as `Err(reason)` or
/// `None`.  All live Steamworks calls run on the game thread.
pub trait Net: Send + Sync + 'static {
    fn available(&self) -> Result<(), String>;
    fn status(&self) -> NetStatus;
    fn local_id(&self) -> Option<u64>;
    fn persona_name(&self, steam_id: Option<u64>) -> Option<String>;

    fn create_lobby(&self, options: CreateLobbyOptions) -> Result<(), String>;
    fn join_lobby(&self, lobby_id: u64) -> Result<(), String>;
    fn leave_lobby(&self) -> Result<(), String>;
    fn current_lobby(&self) -> Option<u64>;
    fn invite_overlay(&self, lobby_id: Option<u64>) -> Result<(), String>;
    fn get_lobby_members(&self, lobby_id: Option<u64>) -> Result<Vec<LobbyMember>, String>;
    fn get_lobby_owner(&self, lobby_id: Option<u64>) -> Option<u64>;
    fn set_lobby_data(&self, key: &str, value: Option<&str>) -> Result<(), String>;
    fn get_lobby_data(&self, key: &str, lobby_id: Option<u64>) -> Option<String>;

    fn send(
        &self,
        peer_id: u64,
        channel: i32,
        payload: &[u8],
        options: SendOptions,
    ) -> Result<(), String>;
    fn close_session(&self, peer_id: u64) -> bool;

    /// Pump pending async call results, lobby diffs, and incoming messages.
    fn poll(&self, channels: &[i32]) -> PollResult;

    /// Fast-path hint for the per-tick game-thread pump.  Returning `false`
    /// lets the tick hook skip entering Lua when no lobby/channel/call is active.
    fn has_active_work(&self) -> bool {
        false
    }

    /// Notify the backend whether any Lua message listeners are currently active
    /// so incoming P2P session requests can be accepted promptly.
    fn set_accept_sessions(&self, _enabled: bool) {}
}

/// Stand-in used when the loader did not install a native Steamworks backend.
pub struct UnavailableNet {
    reason: String,
}

impl Default for UnavailableNet {
    fn default() -> Self {
        Self {
            reason: "the native networking backend is not installed".to_string(),
        }
    }
}

impl UnavailableNet {
    pub fn with_reason(reason: impl Into<String>) -> Self {
        Self {
            reason: reason.into(),
        }
    }
}

impl Net for UnavailableNet {
    fn available(&self) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn status(&self) -> NetStatus {
        NetStatus {
            available: false,
            reason: Some(self.reason.clone()),
            ..NetStatus::default()
        }
    }

    fn local_id(&self) -> Option<u64> {
        None
    }

    fn persona_name(&self, _steam_id: Option<u64>) -> Option<String> {
        None
    }

    fn create_lobby(&self, _options: CreateLobbyOptions) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn join_lobby(&self, _lobby_id: u64) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn leave_lobby(&self) -> Result<(), String> {
        Ok(())
    }

    fn current_lobby(&self) -> Option<u64> {
        None
    }

    fn invite_overlay(&self, _lobby_id: Option<u64>) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn get_lobby_members(&self, _lobby_id: Option<u64>) -> Result<Vec<LobbyMember>, String> {
        Err(self.reason.clone())
    }

    fn get_lobby_owner(&self, _lobby_id: Option<u64>) -> Option<u64> {
        None
    }

    fn set_lobby_data(&self, _key: &str, _value: Option<&str>) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn get_lobby_data(&self, _key: &str, _lobby_id: Option<u64>) -> Option<String> {
        None
    }

    fn send(
        &self,
        _peer_id: u64,
        _channel: i32,
        _payload: &[u8],
        _options: SendOptions,
    ) -> Result<(), String> {
        Err(self.reason.clone())
    }

    fn close_session(&self, _peer_id: u64) -> bool {
        false
    }

    fn poll(&self, _channels: &[i32]) -> PollResult {
        PollResult::default()
    }
}

/// Sent packet recorded by [`MockNet`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MockSentPacket {
    pub peer_id: u64,
    pub channel: i32,
    pub payload: Vec<u8>,
    pub options: SendOptions,
}

#[derive(Default)]
struct MockNetState {
    failure: Option<String>,
    local_id: u64,
    persona_name: String,
    app_id: u32,
    overlay_enabled: bool,
    next_lobby_id: u64,
    current_lobby: Option<u64>,
    lobby_owner: Option<u64>,
    members: Vec<LobbyMember>,
    lobby_data: BTreeMap<String, String>,
    events: VecDeque<NetEvent>,
    inbox: VecDeque<NetMessage>,
    sent: Vec<MockSentPacket>,
    invite_overlays: Vec<u64>,
    closed_sessions: Vec<u64>,
    accept_sessions: bool,
}

/// Recording in-memory fake for `pndm-lua` unit tests.
pub struct MockNet {
    state: Mutex<MockNetState>,
}

impl Default for MockNet {
    fn default() -> Self {
        Self {
            state: Mutex::new(MockNetState {
                failure: None,
                local_id: 76561198000000001,
                persona_name: "PlayerOne".to_string(),
                app_id: 123456,
                overlay_enabled: true,
                next_lobby_id: 109775241000000001,
                ..MockNetState::default()
            }),
        }
    }
}

impl MockNet {
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    pub fn unavailable(reason: &str) -> Arc<Self> {
        let mock = Self::new();
        mock.state.lock().unwrap().failure = Some(reason.to_string());
        mock
    }

    pub fn push_event(&self, event: NetEvent) {
        self.state.lock().unwrap().events.push_back(event);
    }

    pub fn push_message(&self, message: NetMessage) {
        self.state.lock().unwrap().inbox.push_back(message);
    }

    pub fn sent_packets(&self) -> Vec<MockSentPacket> {
        self.state.lock().unwrap().sent.clone()
    }

    pub fn invite_overlays(&self) -> Vec<u64> {
        self.state.lock().unwrap().invite_overlays.clone()
    }

    pub fn accept_sessions_enabled(&self) -> bool {
        self.state.lock().unwrap().accept_sessions
    }
}

impl Net for MockNet {
    fn available(&self) -> Result<(), String> {
        let state = self.state.lock().unwrap();
        match &state.failure {
            Some(reason) => Err(reason.clone()),
            None => Ok(()),
        }
    }

    fn status(&self) -> NetStatus {
        let state = self.state.lock().unwrap();
        let ok = state.failure.is_none();
        NetStatus {
            available: ok,
            reason: state.failure.clone(),
            dll_loaded: ok,
            pipe_active: ok,
            logged_on: ok,
            steam_id: ok.then_some(state.local_id),
            persona_name: ok.then(|| state.persona_name.clone()),
            app_id: ok.then_some(state.app_id),
            lobby_id: state.current_lobby,
            overlay_enabled: ok && state.overlay_enabled,
            relay_status: ok.then_some(100),
        }
    }

    fn local_id(&self) -> Option<u64> {
        let state = self.state.lock().unwrap();
        state.failure.is_none().then_some(state.local_id)
    }

    fn persona_name(&self, steam_id: Option<u64>) -> Option<String> {
        let state = self.state.lock().unwrap();
        if state.failure.is_some() {
            return None;
        }
        match steam_id {
            None => Some(state.persona_name.clone()),
            Some(id) if id == state.local_id => Some(state.persona_name.clone()),
            Some(id) => state
                .members
                .iter()
                .find(|m| m.id == id)
                .map(|m| m.name.clone())
                .or_else(|| Some(format!("SteamUser_{id}"))),
        }
    }

    fn create_lobby(&self, options: CreateLobbyOptions) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if options.max_members < MIN_LOBBY_MEMBERS || options.max_members > MAX_LOBBY_MEMBERS {
            return Err(format!(
                "maxMembers must be between {MIN_LOBBY_MEMBERS} and {MAX_LOBBY_MEMBERS}"
            ));
        }
        let lobby_id = state.next_lobby_id;
        state.next_lobby_id += 1;
        let local_id = state.local_id;
        let persona = state.persona_name.clone();
        state.current_lobby = Some(lobby_id);
        state.lobby_owner = Some(local_id);
        state.lobby_data.clear();
        state.members = vec![LobbyMember {
            id: local_id,
            name: persona,
            is_owner: true,
            is_local: true,
        }];
        state.events.push_back(NetEvent::LobbyCreated {
            ok: true,
            lobby_id: Some(lobby_id),
            owner_id: Some(local_id),
            result: 1,
            reason: None,
        });
        Ok(())
    }

    fn join_lobby(&self, lobby_id: u64) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if lobby_id == 0 {
            return Err("invalid lobbyId".to_string());
        }
        let local_id = state.local_id;
        let persona = state.persona_name.clone();
        state.current_lobby = Some(lobby_id);
        state.lobby_owner = Some(local_id);
        state.members = vec![LobbyMember {
            id: local_id,
            name: persona,
            is_owner: true,
            is_local: true,
        }];
        state.events.push_back(NetEvent::LobbyJoined {
            ok: true,
            lobby_id: Some(lobby_id),
            owner_id: Some(local_id),
            locked: false,
            response: 1,
            reason: None,
        });
        Ok(())
    }

    fn leave_lobby(&self) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        state.current_lobby = None;
        state.lobby_owner = None;
        state.members.clear();
        state.lobby_data.clear();
        Ok(())
    }

    fn current_lobby(&self) -> Option<u64> {
        self.state.lock().unwrap().current_lobby
    }

    fn invite_overlay(&self, lobby_id: Option<u64>) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        let target = lobby_id
            .or(state.current_lobby)
            .ok_or_else(|| "not currently in a lobby".to_string())?;
        state.invite_overlays.push(target);
        Ok(())
    }

    fn get_lobby_members(&self, lobby_id: Option<u64>) -> Result<Vec<LobbyMember>, String> {
        let state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if lobby_id.or(state.current_lobby).is_none() {
            return Ok(Vec::new());
        }
        Ok(state.members.clone())
    }

    fn get_lobby_owner(&self, lobby_id: Option<u64>) -> Option<u64> {
        let state = self.state.lock().unwrap();
        if state.failure.is_some() || lobby_id.or(state.current_lobby).is_none() {
            return None;
        }
        state.lobby_owner
    }

    fn set_lobby_data(&self, key: &str, value: Option<&str>) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        let lobby_id = state
            .current_lobby
            .ok_or_else(|| "not currently in a lobby".to_string())?;
        if key.is_empty() || key.len() > MAX_LOBBY_DATA_KEY_BYTES {
            return Err(format!(
                "lobby data key must be 1..={MAX_LOBBY_DATA_KEY_BYTES} bytes"
            ));
        }
        if let Some(val) = value {
            if val.len() > MAX_LOBBY_DATA_VAL_BYTES {
                return Err(format!(
                    "lobby data value exceeds {MAX_LOBBY_DATA_VAL_BYTES} bytes"
                ));
            }
            state.lobby_data.insert(key.to_string(), val.to_string());
        } else {
            state.lobby_data.remove(key);
        }
        state.events.push_back(NetEvent::LobbyDataUpdated {
            lobby_id,
            key: Some(key.to_string()),
            value: value.map(|v| v.to_string()),
        });
        Ok(())
    }

    fn get_lobby_data(&self, key: &str, lobby_id: Option<u64>) -> Option<String> {
        let state = self.state.lock().unwrap();
        if state.failure.is_some() || lobby_id.or(state.current_lobby).is_none() {
            return None;
        }
        state.lobby_data.get(key).cloned()
    }

    fn send(
        &self,
        peer_id: u64,
        channel: i32,
        payload: &[u8],
        options: SendOptions,
    ) -> Result<(), String> {
        let mut state = self.state.lock().unwrap();
        if let Some(reason) = &state.failure {
            return Err(reason.clone());
        }
        if peer_id == 0 {
            return Err("invalid peerId".to_string());
        }
        if payload.len() > MAX_WIRE_PAYLOAD_BYTES {
            return Err(format!(
                "payload exceeds maximum size ({MAX_WIRE_PAYLOAD_BYTES} bytes)"
            ));
        }
        state.sent.push(MockSentPacket {
            peer_id,
            channel,
            payload: payload.to_vec(),
            options,
        });
        Ok(())
    }

    fn close_session(&self, peer_id: u64) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.failure.is_some() || peer_id == 0 {
            return false;
        }
        state.closed_sessions.push(peer_id);
        true
    }

    fn poll(&self, channels: &[i32]) -> PollResult {
        let mut state = self.state.lock().unwrap();
        let events = state.events.drain(..).collect();
        let mut messages = Vec::new();
        let mut remaining = VecDeque::new();
        while let Some(msg) = state.inbox.pop_front() {
            if channels.is_empty() || channels.contains(&msg.channel) {
                messages.push(msg);
            } else {
                remaining.push_back(msg);
            }
        }
        state.inbox = remaining;
        PollResult { events, messages }
    }

    fn has_active_work(&self) -> bool {
        let state = self.state.lock().unwrap();
        !state.events.is_empty() || !state.inbox.is_empty()
    }

    fn set_accept_sessions(&self, enabled: bool) {
        self.state.lock().unwrap().accept_sessions = enabled;
    }
}
