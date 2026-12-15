//! Dynamic Steamworks Lobbies and P2P networking bridge (`pndm-net`).
//!
//! Attaches lazily to the game's already-loaded `steam_api64.dll` via
//! `GetModuleHandleA` + flat C API exports without ever calling `LoadLibraryA`,
//! `SteamAPI_Init*`, or `SteamAPI_Shutdown`.  Fails soft whenever Steam is
//! absent, uninitialized, or offline.

pub mod abi;

use std::collections::BTreeMap;
use std::ffi::{c_char, c_void, CStr, CString};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use abi::{
    AttachOutcome, LobbyCreatedT, LobbyEnterT, SteamFnTable, SteamNetworkingIdentity,
    SteamNetworkingMessageT, SteamNetworkingMessagesSessionFailedT,
    SteamNetworkingMessagesSessionRequestT, CHAT_ROOM_ENTER_SUCCESS, ERESULT_OK,
    K_I_CALLBACK_LOBBY_CREATED, K_I_CALLBACK_LOBBY_ENTER, SEND_AUTO_RESTART_BROKEN_SESSION,
    SEND_NO_DELAY, SEND_NO_NAGLE, SEND_RELIABLE, SEND_UNRELIABLE,
};

/// Maximum wire payload accepted/sent (64 KiB user payload + 256 bytes framing headroom).
pub const MAX_WIRE_PAYLOAD_BYTES: usize = 65_536 + 256;
pub const MAX_LOBBY_DATA_KEY_BYTES: usize = 255;
pub const MAX_LOBBY_DATA_VAL_BYTES: usize = 8_192;
pub const MIN_LOBBY_MEMBERS: u32 = 2;
pub const MAX_LOBBY_MEMBERS: u32 = 250;

const MAX_MESSAGES_PER_POLL: usize = 64;
const DEFAULT_DIFF_INTERVAL: Duration = Duration::from_millis(100);

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum LobbyType {
    Private = 0,
    #[default]
    FriendsOnly = 1,
    Public = 2,
    Invisible = 3,
}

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

impl SendOptions {
    pub fn to_steam_flags(self) -> i32 {
        let mut flags = if self.reliable {
            SEND_RELIABLE
        } else {
            SEND_UNRELIABLE
        };
        flags |= SEND_AUTO_RESTART_BROKEN_SESSION;
        if self.no_nagle {
            flags |= SEND_NO_NAGLE;
        }
        if self.no_delay && !self.reliable {
            flags |= SEND_NO_DELAY;
        }
        flags
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LobbyMember {
    pub id: u64,
    pub name: String,
    pub is_owner: bool,
    pub is_local: bool,
}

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

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NetMessage {
    pub peer_id: u64,
    pub channel: i32,
    pub payload: Vec<u8>,
    pub reliable: bool,
    pub received_usec: i64,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PollResult {
    pub events: Vec<NetEvent>,
    pub messages: Vec<NetMessage>,
}

// ---------------------------------------------------------------------------
// Global callback trampoline state for ISteamNetworkingMessages
// ---------------------------------------------------------------------------

struct CallbackBridge {
    accept_enabled: bool,
    messages_iface: usize,
    accept_fn: Option<unsafe extern "C" fn(*mut c_void, *const SteamNetworkingIdentity) -> bool>,
    identity_get_id: Option<unsafe extern "C" fn(*const SteamNetworkingIdentity) -> u64>,
    failed_peers: Vec<u64>,
}

impl CallbackBridge {
    const fn new() -> Self {
        Self {
            accept_enabled: false,
            messages_iface: 0,
            accept_fn: None,
            identity_get_id: None,
            failed_peers: Vec::new(),
        }
    }
}

static CALLBACK_BRIDGE: Mutex<CallbackBridge> = Mutex::new(CallbackBridge::new());

unsafe extern "C" fn on_messages_session_request(
    req: *mut SteamNetworkingMessagesSessionRequestT,
) {
    if req.is_null() {
        return;
    }
    let call = {
        let Ok(bridge) = CALLBACK_BRIDGE.lock() else {
            return;
        };
        if bridge.accept_enabled && bridge.messages_iface != 0 {
            bridge.accept_fn.map(|f| (f, bridge.messages_iface))
        } else {
            None
        }
    };
    if let Some((accept_fn, iface)) = call {
        let mut identity = SteamNetworkingIdentity::default();
        identity.bytes.copy_from_slice(&(*req).m_identity_remote);
        let _ = accept_fn(iface as *mut c_void, &identity);
    }
}

unsafe extern "C" fn on_messages_session_failed(
    info: *mut SteamNetworkingMessagesSessionFailedT,
) {
    if info.is_null() {
        return;
    }
    let Ok(mut bridge) = CALLBACK_BRIDGE.lock() else {
        return;
    };
    if let Some(get_id) = bridge.identity_get_id {
        let mut identity = SteamNetworkingIdentity::default();
        identity.bytes.copy_from_slice(&(*info).m_identity_remote);
        let peer_id = get_id(&identity);
        if peer_id != 0 && bridge.failed_peers.len() < 64 {
            bridge.failed_peers.push(peer_id);
        }
    }
}

// ---------------------------------------------------------------------------
// SteamNet engine
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug)]
enum PendingCall {
    CreateLobby(u64),
    JoinLobby { call: u64, requested_lobby: u64 },
}

struct Inner {
    /// Cached resolved function table, or `None` if not yet attached.
    table: Option<SteamFnTable>,
    /// Optional fixed provider (used by unit tests to inject a fake table).
    custom_probe: Option<Box<dyn Fn() -> AttachOutcome + Send + Sync>>,
    /// Current lobby SteamID64, if joined/created by this bridge.
    current_lobby: Option<u64>,
    /// In-flight async matchmaking calls.
    pending_calls: Vec<PendingCall>,
    /// Last-seen lobby member map (steam_id -> persona name) for diffing.
    known_members: BTreeMap<u64, String>,
    /// Last-seen lobby metadata map (key -> value) for diffing.
    known_lobby_data: BTreeMap<String, String>,
    /// Last timestamp when member/data diff ran.
    last_diff: Option<Instant>,
    /// Interval between member/data diffs.
    diff_interval: Duration,
    /// Whether `InitRelayNetworkAccess` + global session callbacks were armed.
    p2p_armed: bool,
    /// Whether Lua listeners requested session acceptance.
    accept_sessions: bool,
    /// Local queued events (e.g. from immediate validation or failure paths).
    queued_events: Vec<NetEvent>,
}

impl Inner {
    fn new(
        custom_probe: Option<Box<dyn Fn() -> AttachOutcome + Send + Sync>>,
        diff_interval: Duration,
    ) -> Self {
        Self {
            table: None,
            custom_probe,
            current_lobby: None,
            pending_calls: Vec::new(),
            known_members: BTreeMap::new(),
            known_lobby_data: BTreeMap::new(),
            last_diff: None,
            diff_interval,
            p2p_armed: false,
            accept_sessions: false,
            queued_events: Vec::new(),
        }
    }

    fn probe(&mut self) -> Result<SteamFnTable, (bool, String)> {
        if let Some(table) = self.table {
            return Ok(table);
        }
        let outcome = match &self.custom_probe {
            Some(f) => f(),
            None => abi::attach_loaded_dll(),
        };
        match outcome {
            AttachOutcome::Attached(table) => {
                self.table = Some(*table);
                Ok(*table)
            }
            AttachOutcome::DllNotLoaded => Err((false, "steam_api64.dll is not loaded".to_string())),
            AttachOutcome::MissingExport(name) => Err((
                true,
                format!("steam_api64.dll is missing required export {name}"),
            )),
            AttachOutcome::UnsupportedPlatform => Err((
                false,
                "Steamworks dynamic bridge is only supported on Windows".to_string(),
            )),
        }
    }

    fn runtime_ready(&mut self) -> Result<ReadyInterfaces, NetStatus> {
        let table = match self.probe() {
            Ok(t) => t,
            Err((dll_loaded, reason)) => {
                return Err(NetStatus {
                    available: false,
                    reason: Some(reason),
                    dll_loaded,
                    lobby_id: self.current_lobby,
                    ..NetStatus::default()
                });
            }
        };

        // SAFETY: `get_hsteam_pipe` and `get_hsteam_user` are safe flat C API
        // queries that return 0 when SteamAPI_Init has not been called.
        let pipe = unsafe { (table.get_hsteam_pipe)() };
        let h_user = unsafe { (table.get_hsteam_user)() };
        if pipe == 0 || h_user == 0 {
            return Err(NetStatus {
                available: false,
                reason: Some("Steamworks is not initialized by the game".to_string()),
                dll_loaded: true,
                pipe_active: false,
                logged_on: false,
                lobby_id: self.current_lobby,
                ..NetStatus::default()
            });
        }

        if let Some(is_running) = table.is_steam_running {
            if !unsafe { is_running() } {
                return Err(NetStatus {
                    available: false,
                    reason: Some("Steam client is not running".to_string()),
                    dll_loaded: true,
                    pipe_active: true,
                    logged_on: false,
                    lobby_id: self.current_lobby,
                    ..NetStatus::default()
                });
            }
        }

        let user = unsafe { (table.steam_user)() };
        let utils = unsafe { (table.steam_utils)() };
        let friends = unsafe { (table.steam_friends)() };
        let matchmaking = unsafe { (table.steam_matchmaking)() };
        let messages = unsafe { (table.steam_networking_messages)() };
        let net_utils = table
            .steam_networking_utils
            .map(|f| unsafe { f() })
            .filter(|p| !p.is_null());

        if user.is_null() || utils.is_null() || matchmaking.is_null() || messages.is_null() {
            return Err(NetStatus {
                available: false,
                reason: Some("Steamworks interfaces are not ready".to_string()),
                dll_loaded: true,
                pipe_active: true,
                logged_on: false,
                lobby_id: self.current_lobby,
                ..NetStatus::default()
            });
        }

        let logged_on = unsafe { (table.user_b_logged_on)(user) };
        let steam_id = unsafe { (table.user_get_steam_id)(user) };
        let app_id = table.utils_get_app_id.map(|f| unsafe { f(utils) });
        let overlay_enabled = table
            .utils_is_overlay_enabled
            .map(|f| unsafe { f(utils) })
            .unwrap_or(false);
        let persona_name = if !friends.is_null() {
            table
                .friends_get_persona_name
                .and_then(|f| cstr_opt(unsafe { f(friends) }))
        } else {
            None
        };
        let relay_status = net_utils.and_then(|nu| {
            table
                .net_utils_get_relay_network_status
                .map(|f| unsafe { f(nu, std::ptr::null_mut()) })
        });

        if !logged_on || steam_id == 0 {
            return Err(NetStatus {
                available: false,
                reason: Some("Steam user is offline or not logged on".to_string()),
                dll_loaded: true,
                pipe_active: true,
                logged_on: false,
                steam_id: (steam_id != 0).then_some(steam_id),
                persona_name,
                app_id,
                lobby_id: self.current_lobby,
                overlay_enabled,
                relay_status,
            });
        }

        Ok(ReadyInterfaces {
            table,
            user,
            utils,
            friends,
            matchmaking,
            messages,
            net_utils,
            steam_id,
            persona_name,
            app_id,
            overlay_enabled,
            relay_status,
        })
    }

    fn arm_p2p(&mut self, ready: &ReadyInterfaces) {
        if self.p2p_armed {
            return;
        }
        self.p2p_armed = true;
        if let Ok(mut bridge) = CALLBACK_BRIDGE.lock() {
            bridge.messages_iface = ready.messages as usize;
            bridge.accept_fn = Some(ready.table.net_accept_session_with_user);
            bridge.identity_get_id = Some(ready.table.identity_get_steam_id64);
            bridge.accept_enabled = self.accept_sessions || self.current_lobby.is_some();
        }
        if let Some(nu) = ready.net_utils {
            if let Some(init_relay) = ready.table.net_utils_init_relay_network_access {
                unsafe { init_relay(nu) };
            }
            if let Some(set_req) = ready.table.net_utils_set_cb_session_request {
                unsafe { set_req(nu, Some(on_messages_session_request)) };
            }
            if let Some(set_fail) = ready.table.net_utils_set_cb_session_failed {
                unsafe { set_fail(nu, Some(on_messages_session_failed)) };
            }
        }
    }

    fn sync_accept_flag(&self) {
        if let Ok(mut bridge) = CALLBACK_BRIDGE.lock() {
            bridge.accept_enabled = self.accept_sessions || self.current_lobby.is_some();
        }
    }

    fn snapshot_members(&self, ready: &ReadyInterfaces, lobby_id: u64) -> BTreeMap<u64, String> {
        let mut map = BTreeMap::new();
        let count = unsafe { (ready.table.mm_get_num_lobby_members)(ready.matchmaking, lobby_id) };
        if count <= 0 {
            return map;
        }
        let capped = (count as usize).min(MAX_LOBBY_MEMBERS as usize);
        for idx in 0..capped {
            let member_id = unsafe {
                (ready.table.mm_get_lobby_member_by_index)(ready.matchmaking, lobby_id, idx as i32)
            };
            if member_id != 0 {
                let name = lookup_persona(ready, member_id);
                map.insert(member_id, name);
            }
        }
        map
    }

    fn snapshot_lobby_data(&self, ready: &ReadyInterfaces, lobby_id: u64) -> BTreeMap<String, String> {
        let mut map = BTreeMap::new();
        let (Some(get_count), Some(get_by_idx)) = (
            ready.table.mm_get_lobby_data_count,
            ready.table.mm_get_lobby_data_by_index,
        ) else {
            return map;
        };
        let count = unsafe { get_count(ready.matchmaking, lobby_id) };
        if count <= 0 {
            return map;
        }
        let capped = (count as usize).min(256);
        let mut key_buf = vec![0u8; MAX_LOBBY_DATA_KEY_BYTES + 1];
        let mut val_buf = vec![0u8; MAX_LOBBY_DATA_VAL_BYTES + 1];
        for idx in 0..capped {
            let ok = unsafe {
                get_by_idx(
                    ready.matchmaking,
                    lobby_id,
                    idx as i32,
                    key_buf.as_mut_ptr() as *mut c_char,
                    key_buf.len() as i32,
                    val_buf.as_mut_ptr() as *mut c_char,
                    val_buf.len() as i32,
                )
            };
            if ok {
                let key = cbuf_to_string(&key_buf);
                let val = cbuf_to_string(&val_buf);
                if !key.is_empty() {
                    map.insert(key, val);
                }
            }
        }
        map
    }
}

struct ReadyInterfaces {
    table: SteamFnTable,
    #[allow(dead_code)]
    user: *mut c_void,
    utils: *mut c_void,
    friends: *mut c_void,
    matchmaking: *mut c_void,
    messages: *mut c_void,
    net_utils: Option<*mut c_void>,
    steam_id: u64,
    persona_name: Option<String>,
    app_id: Option<u32>,
    overlay_enabled: bool,
    relay_status: Option<i32>,
}

fn cstr_opt(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: Steamworks returns null-terminated UTF-8 strings valid until the
    // next API call on the same thread.
    let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
    (!s.is_empty()).then_some(s)
}

fn cbuf_to_string(buf: &[u8]) -> String {
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    String::from_utf8_lossy(&buf[..end]).into_owned()
}

fn lookup_persona(ready: &ReadyInterfaces, steam_id: u64) -> String {
    if steam_id == ready.steam_id {
        if let Some(name) = &ready.persona_name {
            return name.clone();
        }
    }
    if !ready.friends.is_null() {
        if let Some(f) = ready.table.friends_get_friend_persona_name {
            if let Some(name) = cstr_opt(unsafe { f(ready.friends, steam_id) }) {
                return name;
            }
        }
    }
    steam_id.to_string()
}

fn make_identity(table: &SteamFnTable, steam_id: u64) -> SteamNetworkingIdentity {
    let mut id = SteamNetworkingIdentity::default();
    unsafe {
        (table.identity_clear)(&mut id);
        (table.identity_set_steam_id64)(&mut id, steam_id);
    }
    id
}

/// Live Steamworks networking handle.
///
/// Safe to construct even when Steam is absent or offline: it performs no work
/// on construction and attaches lazily on first query or call.
pub struct SteamNet {
    inner: Mutex<Inner>,
    active_work: AtomicBool,
}

impl Default for SteamNet {
    fn default() -> Self {
        Self::new()
    }
}

impl SteamNet {
    pub fn new() -> Self {
        Self {
            inner: Mutex::new(Inner::new(None, DEFAULT_DIFF_INTERVAL)),
            active_work: AtomicBool::new(false),
        }
    }

    /// Construct an instance backed by a custom probe (for deterministic unit tests).
    pub fn with_probe<F>(probe: F, diff_interval: Duration) -> Self
    where
        F: Fn() -> AttachOutcome + Send + Sync + 'static,
    {
        Self {
            inner: Mutex::new(Inner::new(Some(Box::new(probe)), diff_interval)),
            active_work: AtomicBool::new(false),
        }
    }

    fn update_active_hint(&self, inner: &Inner) {
        let active = inner.current_lobby.is_some()
            || !inner.pending_calls.is_empty()
            || !inner.queued_events.is_empty()
            || inner.accept_sessions;
        self.active_work.store(active, Ordering::Relaxed);
    }

    pub fn has_active_work(&self) -> bool {
        self.active_work.load(Ordering::Relaxed)
    }

    pub fn set_accept_sessions(&self, enabled: bool) {
        let Ok(mut inner) = self.inner.lock() else {
            return;
        };
        inner.accept_sessions = enabled;
        if enabled {
            if let Ok(ready) = inner.runtime_ready() {
                inner.arm_p2p(&ready);
            }
        }
        inner.sync_accept_flag();
        self.update_active_hint(&inner);
    }

    pub fn available(&self) -> Result<(), String> {
        let Ok(mut inner) = self.inner.lock() else {
            return Err("networking state lock poisoned".to_string());
        };
        match inner.runtime_ready() {
            Ok(_) => Ok(()),
            Err(status) => Err(status
                .reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())),
        }
    }

    pub fn status(&self) -> NetStatus {
        let Ok(mut inner) = self.inner.lock() else {
            return NetStatus {
                available: false,
                reason: Some("networking state lock poisoned".to_string()),
                ..NetStatus::default()
            };
        };
        match inner.runtime_ready() {
            Ok(ready) => NetStatus {
                available: true,
                reason: None,
                dll_loaded: true,
                pipe_active: true,
                logged_on: true,
                steam_id: Some(ready.steam_id),
                persona_name: ready.persona_name,
                app_id: ready.app_id,
                lobby_id: inner.current_lobby,
                overlay_enabled: ready.overlay_enabled,
                relay_status: ready.relay_status,
            },
            Err(status) => status,
        }
    }

    pub fn local_id(&self) -> Option<u64> {
        let mut inner = self.inner.lock().ok()?;
        inner.runtime_ready().ok().map(|r| r.steam_id)
    }

    pub fn persona_name(&self, steam_id: Option<u64>) -> Option<String> {
        let mut inner = self.inner.lock().ok()?;
        let ready = inner.runtime_ready().ok()?;
        match steam_id {
            None => ready.persona_name,
            Some(0) => None,
            Some(id) => Some(lookup_persona(&ready, id)),
        }
    }

    pub fn create_lobby(&self, options: CreateLobbyOptions) -> Result<(), String> {
        if options.max_members < MIN_LOBBY_MEMBERS || options.max_members > MAX_LOBBY_MEMBERS {
            return Err(format!(
                "maxMembers must be between {MIN_LOBBY_MEMBERS} and {MAX_LOBBY_MEMBERS}"
            ));
        }
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        inner.arm_p2p(&ready);
        if let Some(prev) = inner.current_lobby.take() {
            unsafe { (ready.table.mm_leave_lobby)(ready.matchmaking, prev) };
            inner.known_members.clear();
            inner.known_lobby_data.clear();
        }
        let call = unsafe {
            (ready.table.mm_create_lobby)(
                ready.matchmaking,
                options.lobby_type as i32,
                options.max_members as i32,
            )
        };
        if call == 0 {
            return Err("Steam CreateLobby returned an invalid call handle".to_string());
        }
        inner.pending_calls.push(PendingCall::CreateLobby(call));
        self.update_active_hint(&inner);
        Ok(())
    }

    pub fn join_lobby(&self, lobby_id: u64) -> Result<(), String> {
        if lobby_id == 0 {
            return Err("invalid lobbyId".to_string());
        }
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        inner.arm_p2p(&ready);
        if let Some(prev) = inner.current_lobby.take() {
            if prev != lobby_id {
                unsafe { (ready.table.mm_leave_lobby)(ready.matchmaking, prev) };
            }
            inner.known_members.clear();
            inner.known_lobby_data.clear();
        }
        let call = unsafe { (ready.table.mm_join_lobby)(ready.matchmaking, lobby_id) };
        if call == 0 {
            return Err("Steam JoinLobby returned an invalid call handle".to_string());
        }
        inner.pending_calls.push(PendingCall::JoinLobby {
            call,
            requested_lobby: lobby_id,
        });
        self.update_active_hint(&inner);
        Ok(())
    }

    pub fn leave_lobby(&self) -> Result<(), String> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let lobby = inner.current_lobby.take();
        let members: Vec<u64> = inner.known_members.keys().copied().collect();
        inner.known_members.clear();
        inner.known_lobby_data.clear();
        inner.pending_calls.clear();
        inner.last_diff = None;
        inner.sync_accept_flag();
        self.update_active_hint(&inner);

        if let Some(lobby_id) = lobby {
            if let Ok(ready) = inner.runtime_ready() {
                for peer in members {
                    if peer != ready.steam_id {
                        let identity = make_identity(&ready.table, peer);
                        unsafe {
                            (ready.table.net_close_session_with_user)(ready.messages, &identity)
                        };
                    }
                }
                unsafe { (ready.table.mm_leave_lobby)(ready.matchmaking, lobby_id) };
            }
        }
        Ok(())
    }

    pub fn current_lobby(&self) -> Option<u64> {
        self.inner.lock().ok()?.current_lobby
    }

    pub fn invite_overlay(&self, lobby_id: Option<u64>) -> Result<(), String> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        let target = lobby_id
            .or(inner.current_lobby)
            .ok_or_else(|| "not currently in a lobby".to_string())?;
        if ready.friends.is_null() {
            return Err("ISteamFriends is unavailable".to_string());
        }
        let open = ready
            .table
            .friends_activate_overlay_invite_dialog
            .ok_or_else(|| "ActivateGameOverlayInviteDialog export is unavailable".to_string())?;
        unsafe { open(ready.friends, target) };
        Ok(())
    }

    pub fn get_lobby_members(&self, lobby_id: Option<u64>) -> Result<Vec<LobbyMember>, String> {
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        let Some(target) = lobby_id.or(inner.current_lobby) else {
            return Ok(Vec::new());
        };
        let owner = unsafe { (ready.table.mm_get_lobby_owner)(ready.matchmaking, target) };
        let snapshot = inner.snapshot_members(&ready, target);
        Ok(snapshot
            .into_iter()
            .map(|(id, name)| LobbyMember {
                id,
                name,
                is_owner: id == owner,
                is_local: id == ready.steam_id,
            })
            .collect())
    }

    pub fn get_lobby_owner(&self, lobby_id: Option<u64>) -> Option<u64> {
        let mut inner = self.inner.lock().ok()?;
        let ready = inner.runtime_ready().ok()?;
        let target = lobby_id.or(inner.current_lobby)?;
        let owner = unsafe { (ready.table.mm_get_lobby_owner)(ready.matchmaking, target) };
        (owner != 0).then_some(owner)
    }

    pub fn set_lobby_data(&self, key: &str, value: Option<&str>) -> Result<(), String> {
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
        }
        let c_key = CString::new(key).map_err(|_| "lobby data key contains NUL byte".to_string())?;
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        let lobby_id = inner
            .current_lobby
            .ok_or_else(|| "not currently in a lobby".to_string())?;

        let ok = match value {
            Some(val) => {
                let c_val = CString::new(val)
                    .map_err(|_| "lobby data value contains NUL byte".to_string())?;
                unsafe {
                    (ready.table.mm_set_lobby_data)(
                        ready.matchmaking,
                        lobby_id,
                        c_key.as_ptr(),
                        c_val.as_ptr(),
                    )
                }
            }
            None => {
                if let Some(del) = ready.table.mm_delete_lobby_data {
                    unsafe { del(ready.matchmaking, lobby_id, c_key.as_ptr()) }
                } else {
                    unsafe {
                        (ready.table.mm_set_lobby_data)(
                            ready.matchmaking,
                            lobby_id,
                            c_key.as_ptr(),
                            c"".as_ptr(),
                        )
                    }
                }
            }
        };

        if !ok {
            return Err("Steam SetLobbyData rejected the update (not lobby owner?)".to_string());
        }
        // Force an immediate diff on next poll so local updates are observed promptly.
        inner.last_diff = None;
        Ok(())
    }

    pub fn get_lobby_data(&self, key: &str, lobby_id: Option<u64>) -> Option<String> {
        if key.is_empty() || key.len() > MAX_LOBBY_DATA_KEY_BYTES {
            return None;
        }
        let c_key = CString::new(key).ok()?;
        let mut inner = self.inner.lock().ok()?;
        let ready = inner.runtime_ready().ok()?;
        let target = lobby_id.or(inner.current_lobby)?;
        let ptr = unsafe {
            (ready.table.mm_get_lobby_data)(ready.matchmaking, target, c_key.as_ptr())
        };
        cstr_opt(ptr)
    }

    pub fn send(
        &self,
        peer_id: u64,
        channel: i32,
        payload: &[u8],
        options: SendOptions,
    ) -> Result<(), String> {
        if peer_id == 0 {
            return Err("invalid peerId".to_string());
        }
        if !(0..=65_535).contains(&channel) {
            return Err("channel must be in 0..=65535".to_string());
        }
        if payload.len() > MAX_WIRE_PAYLOAD_BYTES {
            return Err(format!(
                "payload exceeds maximum size ({MAX_WIRE_PAYLOAD_BYTES} bytes)"
            ));
        }
        let mut inner = self
            .inner
            .lock()
            .map_err(|_| "networking state lock poisoned".to_string())?;
        let ready = inner.runtime_ready().map_err(|s| {
            s.reason
                .unwrap_or_else(|| "Steamworks unavailable".to_string())
        })?;
        inner.arm_p2p(&ready);
        let identity = make_identity(&ready.table, peer_id);
        let flags = options.to_steam_flags();
        let data_ptr = if payload.is_empty() {
            std::ptr::null()
        } else {
            payload.as_ptr() as *const c_void
        };
        let result = unsafe {
            (ready.table.net_send_message_to_user)(
                ready.messages,
                &identity,
                data_ptr,
                payload.len() as u32,
                flags,
                channel,
            )
        };
        if result != ERESULT_OK {
            return Err(format!("Steam SendMessageToUser failed (EResult={result})"));
        }
        Ok(())
    }

    pub fn close_session(&self, peer_id: u64) -> bool {
        if peer_id == 0 {
            return false;
        }
        let Ok(mut inner) = self.inner.lock() else {
            return false;
        };
        let Ok(ready) = inner.runtime_ready() else {
            return false;
        };
        let identity = make_identity(&ready.table, peer_id);
        unsafe { (ready.table.net_close_session_with_user)(ready.messages, &identity) }
    }

    pub fn poll(&self, channels: &[i32]) -> PollResult {
        let Ok(mut inner) = self.inner.lock() else {
            return PollResult::default();
        };
        let mut out = PollResult::default();
        if !inner.queued_events.is_empty() {
            out.events.append(&mut inner.queued_events);
        }

        // Drain any failed-session notifications from the global callback bridge.
        if let Ok(mut bridge) = CALLBACK_BRIDGE.lock() {
            for peer_id in bridge.failed_peers.drain(..) {
                out.events.push(NetEvent::SessionFailed {
                    peer_id,
                    reason: "P2P session failed".to_string(),
                });
            }
        }

        let Ok(ready) = inner.runtime_ready() else {
            self.update_active_hint(&inner);
            return out;
        };

        // 1. Poll pending async SteamAPICall_t handles.
        if !inner.pending_calls.is_empty() {
            let calls = std::mem::take(&mut inner.pending_calls);
            let mut still_pending = Vec::new();
            for pending in calls {
                match pending {
                    PendingCall::CreateLobby(call) => {
                        let mut io_failed = false;
                        let completed = unsafe {
                            (ready.table.utils_is_api_call_completed)(
                                ready.utils,
                                call,
                                &mut io_failed,
                            )
                        };
                        if !completed {
                            still_pending.push(pending);
                            continue;
                        }
                        let mut res = LobbyCreatedT::default();
                        let mut call_failed = false;
                        let got = !io_failed
                            && unsafe {
                                (ready.table.utils_get_api_call_result)(
                                    ready.utils,
                                    call,
                                    (&mut res as *mut LobbyCreatedT).cast(),
                                    std::mem::size_of::<LobbyCreatedT>() as i32,
                                    K_I_CALLBACK_LOBBY_CREATED,
                                    &mut call_failed,
                                )
                            };
                        if got && !call_failed && res.m_e_result == ERESULT_OK && res.m_ul_steam_id_lobby != 0 {
                            let lobby_id = res.m_ul_steam_id_lobby;
                            inner.current_lobby = Some(lobby_id);
                            inner.known_members = inner.snapshot_members(&ready, lobby_id);
                            inner.known_lobby_data = inner.snapshot_lobby_data(&ready, lobby_id);
                            inner.last_diff = Some(Instant::now());
                            inner.sync_accept_flag();
                            let owner_id = unsafe {
                                (ready.table.mm_get_lobby_owner)(ready.matchmaking, lobby_id)
                            };
                            out.events.push(NetEvent::LobbyCreated {
                                ok: true,
                                lobby_id: Some(lobby_id),
                                owner_id: (owner_id != 0).then_some(owner_id),
                                result: res.m_e_result,
                                reason: None,
                            });
                        } else {
                            let reason = if io_failed || call_failed || !got {
                                "Steam CreateLobby IO failure".to_string()
                            } else {
                                format!("Steam CreateLobby failed (EResult={})", res.m_e_result)
                            };
                            out.events.push(NetEvent::LobbyCreated {
                                ok: false,
                                lobby_id: None,
                                owner_id: None,
                                result: res.m_e_result,
                                reason: Some(reason),
                            });
                        }
                    }
                    PendingCall::JoinLobby {
                        call,
                        requested_lobby,
                    } => {
                        let mut io_failed = false;
                        let completed = unsafe {
                            (ready.table.utils_is_api_call_completed)(
                                ready.utils,
                                call,
                                &mut io_failed,
                            )
                        };
                        if !completed {
                            still_pending.push(pending);
                            continue;
                        }
                        let mut res = LobbyEnterT::default();
                        let mut call_failed = false;
                        let got = !io_failed
                            && unsafe {
                                (ready.table.utils_get_api_call_result)(
                                    ready.utils,
                                    call,
                                    (&mut res as *mut LobbyEnterT).cast(),
                                    std::mem::size_of::<LobbyEnterT>() as i32,
                                    K_I_CALLBACK_LOBBY_ENTER,
                                    &mut call_failed,
                                )
                            };
                        let ok = got
                            && !call_failed
                            && res.m_e_chat_room_enter_response == CHAT_ROOM_ENTER_SUCCESS
                            && res.m_ul_steam_id_lobby != 0;
                        if ok {
                            let lobby_id = res.m_ul_steam_id_lobby;
                            inner.current_lobby = Some(lobby_id);
                            inner.known_members = inner.snapshot_members(&ready, lobby_id);
                            inner.known_lobby_data = inner.snapshot_lobby_data(&ready, lobby_id);
                            inner.last_diff = Some(Instant::now());
                            inner.sync_accept_flag();
                            let owner_id = unsafe {
                                (ready.table.mm_get_lobby_owner)(ready.matchmaking, lobby_id)
                            };
                            out.events.push(NetEvent::LobbyJoined {
                                ok: true,
                                lobby_id: Some(lobby_id),
                                owner_id: (owner_id != 0).then_some(owner_id),
                                locked: res.m_b_locked != 0,
                                response: res.m_e_chat_room_enter_response,
                                reason: None,
                            });
                        } else {
                            let reason = if io_failed || call_failed || !got {
                                "Steam JoinLobby IO failure".to_string()
                            } else {
                                format!(
                                    "Steam JoinLobby failed (response={})",
                                    res.m_e_chat_room_enter_response
                                )
                            };
                            out.events.push(NetEvent::LobbyJoined {
                                ok: false,
                                lobby_id: Some(requested_lobby),
                                owner_id: None,
                                locked: res.m_b_locked != 0,
                                response: res.m_e_chat_room_enter_response,
                                reason: Some(reason),
                            });
                        }
                    }
                }
            }
            inner.pending_calls = still_pending;
        }

        // 2. Diff active lobby membership and metadata cleanly on the game thread.
        if let Some(lobby_id) = inner.current_lobby {
            let should_diff = inner
                .last_diff
                .map(|t| t.elapsed() >= inner.diff_interval)
                .unwrap_or(true);
            if should_diff {
                inner.last_diff = Some(Instant::now());
                let current_members = inner.snapshot_members(&ready, lobby_id);
                for (&member_id, name) in &current_members {
                    if !inner.known_members.contains_key(&member_id) {
                        out.events.push(NetEvent::MemberJoined {
                            lobby_id,
                            member_id,
                            name: name.clone(),
                        });
                    }
                }
                for (&member_id, name) in &inner.known_members {
                    if !current_members.contains_key(&member_id) {
                        out.events.push(NetEvent::MemberLeft {
                            lobby_id,
                            member_id,
                            name: name.clone(),
                        });
                    }
                }
                inner.known_members = current_members;

                let current_data = inner.snapshot_lobby_data(&ready, lobby_id);
                for (key, val) in &current_data {
                    if inner.known_lobby_data.get(key) != Some(val) {
                        out.events.push(NetEvent::LobbyDataUpdated {
                            lobby_id,
                            key: Some(key.clone()),
                            value: Some(val.clone()),
                        });
                    }
                }
                for key in inner.known_lobby_data.keys() {
                    if !current_data.contains_key(key) {
                        out.events.push(NetEvent::LobbyDataUpdated {
                            lobby_id,
                            key: Some(key.clone()),
                            value: None,
                        });
                    }
                }
                inner.known_lobby_data = current_data;
            }
        }

        // 3. Receive P2P messages on requested channels (or default channel 0).
        if inner.p2p_armed || inner.accept_sessions || inner.current_lobby.is_some() {
            if !inner.p2p_armed {
                inner.arm_p2p(&ready);
            }
            let effective_channels: &[i32] = if channels.is_empty() { &[0] } else { channels };
            let mut raw_ptrs = [std::ptr::null_mut::<SteamNetworkingMessageT>(); MAX_MESSAGES_PER_POLL];
            for &ch in effective_channels {
                if !(0..=65_535).contains(&ch) {
                    continue;
                }
                let count = unsafe {
                    (ready.table.net_receive_messages_on_channel)(
                        ready.messages,
                        ch,
                        raw_ptrs.as_mut_ptr(),
                        MAX_MESSAGES_PER_POLL as i32,
                    )
                };
                if count <= 0 {
                    continue;
                }
                let n = (count as usize).min(MAX_MESSAGES_PER_POLL);
                for msg_ptr in raw_ptrs.iter().take(n) {
                    let msg_ptr = *msg_ptr;
                    if msg_ptr.is_null() {
                        continue;
                    }
                    // SAFETY: Steamworks owns the message until `message_release`
                    // is called below; we copy out bounded bytes then always release.
                    unsafe {
                        let msg = &*msg_ptr;
                        let mut identity = SteamNetworkingIdentity::default();
                        identity.bytes.copy_from_slice(&msg.m_identity_peer);
                        let peer_id = (ready.table.identity_get_steam_id64)(&identity);
                        let cb_size = msg.m_cb_size;
                        if cb_size >= 0 && (cb_size as usize) <= MAX_WIRE_PAYLOAD_BYTES {
                            let payload = if cb_size == 0 || msg.m_p_data.is_null() {
                                Vec::new()
                            } else {
                                std::slice::from_raw_parts(
                                    msg.m_p_data as *const u8,
                                    cb_size as usize,
                                )
                                .to_vec()
                            };
                            out.messages.push(NetMessage {
                                peer_id,
                                channel: msg.m_n_channel,
                                payload,
                                reliable: (msg.m_n_flags & SEND_RELIABLE) != 0,
                                received_usec: msg.m_usec_time_received,
                            });
                        }
                        (ready.table.message_release)(msg_ptr);
                    }
                }
            }
        }

        self.update_active_hint(&inner);
        out
    }
}

impl Drop for SteamNet {
    fn drop(&mut self) {
        if let Ok(mut inner) = self.inner.lock() {
            if inner.p2p_armed {
                if let Ok(ready) = inner.runtime_ready() {
                    if let Some(nu) = ready.net_utils {
                        if let Some(set_req) = ready.table.net_utils_set_cb_session_request {
                            unsafe { set_req(nu, None) };
                        }
                        if let Some(set_fail) = ready.table.net_utils_set_cb_session_failed {
                            unsafe { set_fail(nu, None) };
                        }
                    }
                }
                if let Ok(mut bridge) = CALLBACK_BRIDGE.lock() {
                    bridge.accept_enabled = false;
                    bridge.messages_iface = 0;
                    bridge.accept_fn = None;
                    bridge.identity_get_id = None;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex as StdMutex;

    // Fake Steamworks flat C API state for deterministic cross-platform tests.
    // Tests serialize access via TEST_LOCK.
    static TEST_LOCK: StdMutex<()> = StdMutex::new(());

    #[derive(Default)]
    struct FakeSteam {
        running: bool,
        pipe: i32,
        h_user: i32,
        logged_on: bool,
        steam_id: u64,
        app_id: u32,
        overlay: bool,
        persona: CString,
        lobby_id: u64,
        lobby_owner: u64,
        members: Vec<u64>,
        lobby_data: BTreeMap<String, String>,
        create_call_done: bool,
        create_result: i32,
        join_call_done: bool,
        join_response: u32,
        sent: Vec<(u64, i32, i32, Vec<u8>)>,
        inbox: Vec<(u64, i32, i32, Vec<u8>)>,
        released_msgs: usize,
        invites: Vec<u64>,
        left_lobbies: Vec<u64>,
        closed_sessions: Vec<u64>,
        relay_init_called: bool,
    }

    static FAKE: StdMutex<Option<FakeSteam>> = StdMutex::new(None);
    static DUMMY_IFACE: usize = 0x1000;

    fn reset_fake(init: impl FnOnce(&mut FakeSteam)) {
        let mut f = FakeSteam {
            running: true,
            pipe: 1,
            h_user: 1,
            logged_on: true,
            steam_id: 76561198000000100,
            app_id: 345678,
            overlay: true,
            persona: CString::new("HostPlayer").unwrap(),
            lobby_id: 109775241000000999,
            lobby_owner: 76561198000000100,
            members: vec![76561198000000100],
            create_call_done: true,
            create_result: ERESULT_OK,
            join_call_done: true,
            join_response: CHAT_ROOM_ENTER_SUCCESS,
            ..FakeSteam::default()
        };
        init(&mut f);
        *FAKE.lock().unwrap() = Some(f);
    }

    unsafe extern "C" fn f_running() -> bool {
        FAKE.lock().unwrap().as_ref().unwrap().running
    }
    unsafe extern "C" fn f_pipe() -> i32 {
        FAKE.lock().unwrap().as_ref().unwrap().pipe
    }
    unsafe extern "C" fn f_huser() -> i32 {
        FAKE.lock().unwrap().as_ref().unwrap().h_user
    }
    unsafe extern "C" fn f_iface() -> *mut c_void {
        DUMMY_IFACE as *mut c_void
    }
    unsafe extern "C" fn f_logged_on(_: *mut c_void) -> bool {
        FAKE.lock().unwrap().as_ref().unwrap().logged_on
    }
    unsafe extern "C" fn f_steam_id(_: *mut c_void) -> u64 {
        FAKE.lock().unwrap().as_ref().unwrap().steam_id
    }
    unsafe extern "C" fn f_app_id(_: *mut c_void) -> u32 {
        FAKE.lock().unwrap().as_ref().unwrap().app_id
    }
    unsafe extern "C" fn f_overlay(_: *mut c_void) -> bool {
        FAKE.lock().unwrap().as_ref().unwrap().overlay
    }
    unsafe extern "C" fn f_persona(_: *mut c_void) -> *const c_char {
        FAKE.lock().unwrap().as_ref().unwrap().persona.as_ptr()
    }
    unsafe extern "C" fn f_friend_persona(_: *mut c_void, _: u64) -> *const c_char {
        c"FriendPeer".as_ptr()
    }
    unsafe extern "C" fn f_invite(_: *mut c_void, lobby: u64) {
        FAKE.lock().unwrap().as_mut().unwrap().invites.push(lobby);
    }
    unsafe extern "C" fn f_create_lobby(_: *mut c_void, _: i32, _: i32) -> u64 {
        42
    }
    unsafe extern "C" fn f_join_lobby(_: *mut c_void, _: u64) -> u64 {
        43
    }
    unsafe extern "C" fn f_leave_lobby(_: *mut c_void, lobby: u64) {
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .left_lobbies
            .push(lobby);
    }
    unsafe extern "C" fn f_is_completed(_: *mut c_void, call: u64, failed: *mut bool) -> bool {
        *failed = false;
        let g = FAKE.lock().unwrap();
        let f = g.as_ref().unwrap();
        if call == 42 {
            f.create_call_done
        } else {
            f.join_call_done
        }
    }
    unsafe extern "C" fn f_get_call_result(
        _: *mut c_void,
        call: u64,
        out: *mut c_void,
        _size: i32,
        cb: i32,
        failed: *mut bool,
    ) -> bool {
        *failed = false;
        let g = FAKE.lock().unwrap();
        let f = g.as_ref().unwrap();
        if call == 42 && cb == K_I_CALLBACK_LOBBY_CREATED {
            let p = out as *mut LobbyCreatedT;
            *p = LobbyCreatedT {
                m_e_result: f.create_result,
                _pad: 0,
                m_ul_steam_id_lobby: f.lobby_id,
            };
            true
        } else if call == 43 && cb == K_I_CALLBACK_LOBBY_ENTER {
            let p = out as *mut LobbyEnterT;
            *p = LobbyEnterT {
                m_ul_steam_id_lobby: f.lobby_id,
                m_rgf_chat_permissions: 0,
                m_b_locked: 0,
                _pad0: [0; 3],
                m_e_chat_room_enter_response: f.join_response,
                _pad1: 0,
            };
            true
        } else {
            false
        }
    }
    unsafe extern "C" fn f_num_members(_: *mut c_void, _: u64) -> i32 {
        FAKE.lock().unwrap().as_ref().unwrap().members.len() as i32
    }
    unsafe extern "C" fn f_member_by_index(_: *mut c_void, _: u64, idx: i32) -> u64 {
        FAKE.lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .members
            .get(idx as usize)
            .copied()
            .unwrap_or(0)
    }
    unsafe extern "C" fn f_lobby_owner(_: *mut c_void, _: u64) -> u64 {
        FAKE.lock().unwrap().as_ref().unwrap().lobby_owner
    }
    unsafe extern "C" fn f_get_lobby_data(
        _: *mut c_void,
        _: u64,
        key: *const c_char,
    ) -> *const c_char {
        static BUF: StdMutex<Option<CString>> = StdMutex::new(None);
        let k = CStr::from_ptr(key).to_string_lossy().into_owned();
        let val = FAKE
            .lock()
            .unwrap()
            .as_ref()
            .unwrap()
            .lobby_data
            .get(&k)
            .cloned();
        match val {
            Some(v) => {
                let c = CString::new(v).unwrap();
                let mut slot = BUF.lock().unwrap();
                *slot = Some(c);
                slot.as_ref().unwrap().as_ptr()
            }
            None => c"".as_ptr(),
        }
    }
    unsafe extern "C" fn f_set_lobby_data(
        _: *mut c_void,
        _: u64,
        key: *const c_char,
        val: *const c_char,
    ) -> bool {
        let k = CStr::from_ptr(key).to_string_lossy().into_owned();
        let v = CStr::from_ptr(val).to_string_lossy().into_owned();
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .lobby_data
            .insert(k, v);
        true
    }
    unsafe extern "C" fn f_del_lobby_data(_: *mut c_void, _: u64, key: *const c_char) -> bool {
        let k = CStr::from_ptr(key).to_string_lossy().into_owned();
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .lobby_data
            .remove(&k);
        true
    }
    unsafe extern "C" fn f_data_count(_: *mut c_void, _: u64) -> i32 {
        FAKE.lock().unwrap().as_ref().unwrap().lobby_data.len() as i32
    }
    unsafe extern "C" fn f_data_by_idx(
        _: *mut c_void,
        _: u64,
        idx: i32,
        kbuf: *mut c_char,
        klen: i32,
        vbuf: *mut c_char,
        vlen: i32,
    ) -> bool {
        let g = FAKE.lock().unwrap();
        let f = g.as_ref().unwrap();
        let Some((k, v)) = f.lobby_data.iter().nth(idx as usize) else {
            return false;
        };
        let kb = k.as_bytes();
        let vb = v.as_bytes();
        if kb.len() + 1 > klen as usize || vb.len() + 1 > vlen as usize {
            return false;
        }
        std::ptr::copy_nonoverlapping(kb.as_ptr(), kbuf as *mut u8, kb.len());
        *(kbuf as *mut u8).add(kb.len()) = 0;
        std::ptr::copy_nonoverlapping(vb.as_ptr(), vbuf as *mut u8, vb.len());
        *(vbuf as *mut u8).add(vb.len()) = 0;
        true
    }
    unsafe extern "C" fn f_id_clear(id: *mut SteamNetworkingIdentity) {
        let bytes = &mut (*id).bytes;
        bytes.fill(0);
    }
    unsafe extern "C" fn f_id_set(id: *mut SteamNetworkingIdentity, sid: u64) {
        let bytes = &mut (*id).bytes;
        bytes[0..4].copy_from_slice(&16u32.to_le_bytes());
        bytes[4..8].copy_from_slice(&8u32.to_le_bytes());
        bytes[8..16].copy_from_slice(&sid.to_le_bytes());
    }
    unsafe extern "C" fn f_id_get(id: *const SteamNetworkingIdentity) -> u64 {
        let bytes = &(*id).bytes;
        let ty = u32::from_le_bytes(bytes[0..4].try_into().unwrap());
        if ty != 16 {
            return 0;
        }
        u64::from_le_bytes(bytes[8..16].try_into().unwrap())
    }
    unsafe extern "C" fn f_send(
        _: *mut c_void,
        id: *const SteamNetworkingIdentity,
        data: *const c_void,
        len: u32,
        flags: i32,
        channel: i32,
    ) -> i32 {
        let peer = f_id_get(id);
        let bytes = if len == 0 || data.is_null() {
            Vec::new()
        } else {
            std::slice::from_raw_parts(data as *const u8, len as usize).to_vec()
        };
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .sent
            .push((peer, channel, flags, bytes));
        ERESULT_OK
    }
    unsafe extern "C" fn f_recv(
        _: *mut c_void,
        channel: i32,
        out: *mut *mut SteamNetworkingMessageT,
        max: i32,
    ) -> i32 {
        let mut g = FAKE.lock().unwrap();
        let f = g.as_mut().unwrap();
        let mut count = 0usize;
        let mut keep = Vec::new();
        for item in f.inbox.drain(..) {
            if item.1 == channel && count < max as usize {
                let mut payload = item.3.into_boxed_slice();
                let data_ptr = payload.as_mut_ptr() as *mut c_void;
                let len = payload.len() as i32;
                let _ = Box::into_raw(payload);
                let mut ident = SteamNetworkingIdentity::default();
                f_id_set(&mut ident, item.0);
                let msg = Box::new(SteamNetworkingMessageT {
                    m_p_data: data_ptr,
                    m_cb_size: len,
                    m_conn: 1,
                    m_identity_peer: ident.bytes,
                    m_n_conn_user_data: 0,
                    m_usec_time_received: 123456,
                    m_n_message_number: 1,
                    m_pfn_free_data: std::ptr::null(),
                    m_pfn_release: std::ptr::null(),
                    m_n_channel: item.1,
                    m_n_flags: item.2,
                    m_n_user_data: 0,
                    m_idx_lane: 0,
                    _pad: [0; 6],
                });
                *out.add(count) = Box::into_raw(msg);
                count += 1;
            } else {
                keep.push(item);
            }
        }
        f.inbox = keep;
        count as i32
    }
    unsafe extern "C" fn f_release(msg: *mut SteamNetworkingMessageT) {
        if !msg.is_null() {
            let boxed = Box::from_raw(msg);
            if !boxed.m_p_data.is_null() && boxed.m_cb_size > 0 {
                let slice = std::ptr::slice_from_raw_parts_mut(
                    boxed.m_p_data as *mut u8,
                    boxed.m_cb_size as usize,
                );
                let _ = Box::from_raw(slice);
            }
            FAKE.lock().unwrap().as_mut().unwrap().released_msgs += 1;
        }
    }
    unsafe extern "C" fn f_accept(_: *mut c_void, _: *const SteamNetworkingIdentity) -> bool {
        true
    }
    unsafe extern "C" fn f_close(_: *mut c_void, id: *const SteamNetworkingIdentity) -> bool {
        let peer = f_id_get(id);
        FAKE.lock()
            .unwrap()
            .as_mut()
            .unwrap()
            .closed_sessions
            .push(peer);
        true
    }
    unsafe extern "C" fn f_init_relay(_: *mut c_void) {
        FAKE.lock().unwrap().as_mut().unwrap().relay_init_called = true;
    }
    unsafe extern "C" fn f_relay_status(_: *mut c_void, _: *mut c_void) -> i32 {
        100
    }
    unsafe extern "C" fn f_set_cb_req(
        _: *mut c_void,
        _: Option<abi::FnMessagesSessionRequest>,
    ) -> bool {
        true
    }
    unsafe extern "C" fn f_set_cb_fail(
        _: *mut c_void,
        _: Option<abi::FnMessagesSessionFailed>,
    ) -> bool {
        true
    }

    fn fake_table() -> SteamFnTable {
        SteamFnTable {
            is_steam_running: Some(f_running),
            get_hsteam_pipe: f_pipe,
            get_hsteam_user: f_huser,
            steam_user: f_iface,
            steam_utils: f_iface,
            steam_friends: f_iface,
            steam_matchmaking: f_iface,
            steam_networking_messages: f_iface,
            steam_networking_utils: Some(f_iface),
            user_b_logged_on: f_logged_on,
            user_get_steam_id: f_steam_id,
            utils_get_app_id: Some(f_app_id),
            utils_is_overlay_enabled: Some(f_overlay),
            utils_is_api_call_completed: f_is_completed,
            utils_get_api_call_result: f_get_call_result,
            friends_get_persona_name: Some(f_persona),
            friends_get_friend_persona_name: Some(f_friend_persona),
            friends_activate_overlay_invite_dialog: Some(f_invite),
            mm_create_lobby: f_create_lobby,
            mm_join_lobby: f_join_lobby,
            mm_leave_lobby: f_leave_lobby,
            mm_get_num_lobby_members: f_num_members,
            mm_get_lobby_member_by_index: f_member_by_index,
            mm_get_lobby_owner: f_lobby_owner,
            mm_get_lobby_data: f_get_lobby_data,
            mm_set_lobby_data: f_set_lobby_data,
            mm_delete_lobby_data: Some(f_del_lobby_data),
            mm_get_lobby_data_count: Some(f_data_count),
            mm_get_lobby_data_by_index: Some(f_data_by_idx),
            net_send_message_to_user: f_send,
            net_receive_messages_on_channel: f_recv,
            net_accept_session_with_user: f_accept,
            net_close_session_with_user: f_close,
            net_utils_init_relay_network_access: Some(f_init_relay),
            net_utils_get_relay_network_status: Some(f_relay_status),
            net_utils_set_cb_session_request: Some(f_set_cb_req),
            net_utils_set_cb_session_failed: Some(f_set_cb_fail),
            identity_clear: f_id_clear,
            identity_set_steam_id64: f_id_set,
            identity_get_steam_id64: f_id_get,
            message_release: f_release,
        }
    }

    #[test]
    fn fails_soft_when_dll_absent_or_steam_offline() {
        let _lock = TEST_LOCK.lock().unwrap();
        let absent = SteamNet::with_probe(|| AttachOutcome::DllNotLoaded, Duration::ZERO);
        assert!(absent.available().is_err());
        let st = absent.status();
        assert!(!st.available && !st.dll_loaded);

        reset_fake(|f| f.pipe = 0);
        let uninit = SteamNet::with_probe(
            || AttachOutcome::Attached(Box::new(fake_table())),
            Duration::ZERO,
        );
        let err = uninit.available().unwrap_err();
        assert!(err.contains("not initialized"), "got: {err}");
        let st = uninit.status();
        assert!(st.dll_loaded && !st.pipe_active && !st.available);

        reset_fake(|f| f.logged_on = false);
        let offline = SteamNet::with_probe(
            || AttachOutcome::Attached(Box::new(fake_table())),
            Duration::ZERO,
        );
        let err = offline.available().unwrap_err();
        assert!(err.contains("offline"), "got: {err}");
        let st = offline.status();
        assert!(st.dll_loaded && st.pipe_active && !st.logged_on && !st.available);
    }

    #[test]
    fn lobby_lifecycle_diffs_members_and_data_and_cleans_up_on_leave() {
        let _lock = TEST_LOCK.lock().unwrap();
        reset_fake(|_| {});
        let net = SteamNet::with_probe(
            || AttachOutcome::Attached(Box::new(fake_table())),
            Duration::ZERO,
        );
        assert!(net.available().is_ok());

        net.create_lobby(CreateLobbyOptions {
            lobby_type: LobbyType::FriendsOnly,
            max_members: 4,
        })
        .unwrap();
        let polled = net.poll(&[0]);
        assert_eq!(polled.events.len(), 1);
        assert!(matches!(
            polled.events[0],
            NetEvent::LobbyCreated {
                ok: true,
                lobby_id: Some(109775241000000999),
                ..
            }
        ));
        assert_eq!(net.current_lobby(), Some(109775241000000999));

        net.invite_overlay(None).unwrap();
        assert_eq!(
            FAKE.lock().unwrap().as_ref().unwrap().invites,
            vec![109775241000000999]
        );

        // Simulate peer joining and lobby data changing
        {
            let mut g = FAKE.lock().unwrap();
            g.as_mut().unwrap().members.push(76561198000000200);
        }
        net.set_lobby_data("mode", Some("coop")).unwrap();
        assert_eq!(net.get_lobby_data("mode", None).as_deref(), Some("coop"));

        let polled = net.poll(&[0]);
        assert!(polled.events.iter().any(|e| matches!(
            e,
            NetEvent::MemberJoined {
                member_id: 76561198000000200,
                ..
            }
        )));
        assert!(polled.events.iter().any(|e| matches!(
            e,
            NetEvent::LobbyDataUpdated {
                key: Some(k),
                value: Some(v),
                ..
            } if k == "mode" && v == "coop"
        )));

        // Simulate peer leaving and key deletion
        {
            let mut g = FAKE.lock().unwrap();
            g.as_mut().unwrap().members.retain(|&id| id != 76561198000000200);
        }
        net.set_lobby_data("mode", None).unwrap();
        let polled = net.poll(&[0]);
        assert!(polled.events.iter().any(|e| matches!(
            e,
            NetEvent::MemberLeft {
                member_id: 76561198000000200,
                ..
            }
        )));
        assert!(polled.events.iter().any(|e| matches!(
            e,
            NetEvent::LobbyDataUpdated {
                key: Some(k),
                value: None,
                ..
            } if k == "mode"
        )));

        net.leave_lobby().unwrap();
        assert_eq!(net.current_lobby(), None);
        assert_eq!(
            FAKE.lock().unwrap().as_ref().unwrap().left_lobbies,
            vec![109775241000000999]
        );
    }

    #[test]
    fn p2p_send_bounds_and_receive_releases_messages() {
        let _lock = TEST_LOCK.lock().unwrap();
        reset_fake(|_| {});
        let net = SteamNet::with_probe(
            || AttachOutcome::Attached(Box::new(fake_table())),
            Duration::ZERO,
        );

        // Oversized payload rejected before touching Steam
        let huge = vec![0u8; MAX_WIRE_PAYLOAD_BYTES + 1];
        assert!(net
            .send(76561198000000200, 0, &huge, SendOptions::default())
            .is_err());

        // Reliable & unreliable sends
        net.send(
            76561198000000200,
            0,
            b"ping",
            SendOptions {
                reliable: true,
                no_nagle: false,
                no_delay: false,
            },
        )
        .unwrap();
        net.send(
            76561198000000200,
            0,
            b"pos",
            SendOptions {
                reliable: false,
                no_nagle: false,
                no_delay: true,
            },
        )
        .unwrap();
        {
            let g = FAKE.lock().unwrap();
            let sent = &g.as_ref().unwrap().sent;
            assert_eq!(sent.len(), 2);
            assert_eq!(sent[0].2, SEND_RELIABLE | SEND_AUTO_RESTART_BROKEN_SESSION);
            assert_eq!(sent[0].3, b"ping");
            assert_eq!(
                sent[1].2,
                SEND_UNRELIABLE | SEND_AUTO_RESTART_BROKEN_SESSION | SEND_NO_DELAY
            );
            assert_eq!(sent[1].3, b"pos");
            assert!(g.as_ref().unwrap().relay_init_called);
        }

        // Receive & verify release
        {
            let mut g = FAKE.lock().unwrap();
            g.as_mut()
                .unwrap()
                .inbox
                .push((76561198000000200, 0, SEND_RELIABLE, b"pong".to_vec()));
        }
        let polled = net.poll(&[0]);
        assert_eq!(polled.messages.len(), 1);
        assert_eq!(polled.messages[0].peer_id, 76561198000000200);
        assert_eq!(polled.messages[0].payload, b"pong");
        assert!(polled.messages[0].reliable);
        assert_eq!(FAKE.lock().unwrap().as_ref().unwrap().released_msgs, 1);
    }
}
