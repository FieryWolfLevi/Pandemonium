//! Steamworks flat C API ABI definitions (Steamworks SDK v1.64, Windows x64).
//!
//! All bindings attach dynamically to the game's already-loaded
//! `steam_api64.dll` via `GetModuleHandleA` + `GetProcAddress`.  This crate
//! NEVER calls `LoadLibraryA`, `SteamAPI_Init*`, or `SteamAPI_Shutdown`.

use std::ffi::{c_char, c_void};

/// `EResult::k_EResultOK`.
pub const ERESULT_OK: i32 = 1;

/// `EChatRoomEnterResponse::k_EChatRoomEnterResponseSuccess`.
pub const CHAT_ROOM_ENTER_SUCCESS: u32 = 1;

/// Callback IDs for `ISteamUtils::GetAPICallResult`.
pub const K_I_CALLBACK_LOBBY_ENTER: i32 = 504;
pub const K_I_CALLBACK_LOBBY_CREATED: i32 = 513;

/// `ISteamNetworkingMessages::SendMessageToUser` send flags (`steamnetworkingtypes.h`).
pub const SEND_UNRELIABLE: i32 = 0;
pub const SEND_NO_NAGLE: i32 = 1;
pub const SEND_NO_DELAY: i32 = 4;
pub const SEND_RELIABLE: i32 = 8;
pub const SEND_AUTO_RESTART_BROKEN_SESSION: i32 = 32;

/// `LobbyCreated_t` under `#pragma pack(push, 8)` (Windows x64).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct LobbyCreatedT {
    pub m_e_result: i32,
    pub _pad: u32,
    pub m_ul_steam_id_lobby: u64,
}

/// `LobbyEnter_t` under `#pragma pack(push, 8)` (Windows x64).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct LobbyEnterT {
    pub m_ul_steam_id_lobby: u64,
    pub m_rgf_chat_permissions: u32,
    pub m_b_locked: u8,
    pub _pad0: [u8; 3],
    pub m_e_chat_room_enter_response: u32,
    pub _pad1: u32,
}

/// `SteamNetworkingIdentity` (136 bytes packed, manipulated via Steam flat helpers).
#[repr(C, align(8))]
#[derive(Clone, Copy)]
pub struct SteamNetworkingIdentity {
    pub bytes: [u8; 136],
}

impl Default for SteamNetworkingIdentity {
    fn default() -> Self {
        Self { bytes: [0u8; 136] }
    }
}

/// `SteamNetworkingMessage_t` layout verified against Steamv164 `steam_api64.dll`
/// (`SteamAPI_SteamNetworkingMessage_t_Release` jumps to `[rcx + 0xB8]`).
#[repr(C)]
pub struct SteamNetworkingMessageT {
    pub m_p_data: *mut c_void,
    pub m_cb_size: i32,
    pub m_conn: u32,
    pub m_identity_peer: [u8; 136],
    pub m_n_conn_user_data: i64,
    pub m_usec_time_received: i64,
    pub m_n_message_number: i64,
    pub m_pfn_free_data: *const c_void,
    pub m_pfn_release: *const c_void,
    pub m_n_channel: i32,
    pub m_n_flags: i32,
    pub m_n_user_data: i64,
    pub m_idx_lane: u16,
    pub _pad: [u8; 6],
}

/// `SteamNetworkingMessagesSessionRequest_t` (`k_iCallback = 1251`).
#[repr(C)]
pub struct SteamNetworkingMessagesSessionRequestT {
    pub m_identity_remote: [u8; 136],
}

/// Prefix of `SteamNetworkingMessagesSessionFailed_t` (`k_iCallback = 1252`).
/// `SteamNetConnectionInfo_t` begins with `SteamNetworkingIdentity m_identityRemote`.
#[repr(C)]
pub struct SteamNetworkingMessagesSessionFailedT {
    pub m_identity_remote: [u8; 136],
}

pub type FnMessagesSessionRequest =
    unsafe extern "C" fn(*mut SteamNetworkingMessagesSessionRequestT);
pub type FnMessagesSessionFailed =
    unsafe extern "C" fn(*mut SteamNetworkingMessagesSessionFailedT);

/// Resolved flat C API entry points from `steam_api64.dll`.
#[derive(Clone, Copy)]
pub struct SteamFnTable {
    // Core runtime checks
    pub is_steam_running: Option<unsafe extern "C" fn() -> bool>,
    pub get_hsteam_pipe: unsafe extern "C" fn() -> i32,
    pub get_hsteam_user: unsafe extern "C" fn() -> i32,

    // Interface getters
    pub steam_user: unsafe extern "C" fn() -> *mut c_void,
    pub steam_utils: unsafe extern "C" fn() -> *mut c_void,
    pub steam_friends: unsafe extern "C" fn() -> *mut c_void,
    pub steam_matchmaking: unsafe extern "C" fn() -> *mut c_void,
    pub steam_networking_messages: unsafe extern "C" fn() -> *mut c_void,
    pub steam_networking_utils: Option<unsafe extern "C" fn() -> *mut c_void>,

    // ISteamUser
    pub user_b_logged_on: unsafe extern "C" fn(*mut c_void) -> bool,
    pub user_get_steam_id: unsafe extern "C" fn(*mut c_void) -> u64,

    // ISteamUtils
    pub utils_get_app_id: Option<unsafe extern "C" fn(*mut c_void) -> u32>,
    pub utils_is_overlay_enabled: Option<unsafe extern "C" fn(*mut c_void) -> bool>,
    pub utils_is_api_call_completed:
        unsafe extern "C" fn(*mut c_void, u64, *mut bool) -> bool,
    pub utils_get_api_call_result:
        unsafe extern "C" fn(*mut c_void, u64, *mut c_void, i32, i32, *mut bool) -> bool,

    // ISteamFriends
    pub friends_get_persona_name: Option<unsafe extern "C" fn(*mut c_void) -> *const c_char>,
    pub friends_get_friend_persona_name:
        Option<unsafe extern "C" fn(*mut c_void, u64) -> *const c_char>,
    pub friends_activate_overlay_invite_dialog:
        Option<unsafe extern "C" fn(*mut c_void, u64)>,

    // ISteamMatchmaking
    pub mm_create_lobby: unsafe extern "C" fn(*mut c_void, i32, i32) -> u64,
    pub mm_join_lobby: unsafe extern "C" fn(*mut c_void, u64) -> u64,
    pub mm_leave_lobby: unsafe extern "C" fn(*mut c_void, u64),
    pub mm_get_num_lobby_members: unsafe extern "C" fn(*mut c_void, u64) -> i32,
    pub mm_get_lobby_member_by_index: unsafe extern "C" fn(*mut c_void, u64, i32) -> u64,
    pub mm_get_lobby_owner: unsafe extern "C" fn(*mut c_void, u64) -> u64,
    pub mm_get_lobby_data:
        unsafe extern "C" fn(*mut c_void, u64, *const c_char) -> *const c_char,
    pub mm_set_lobby_data:
        unsafe extern "C" fn(*mut c_void, u64, *const c_char, *const c_char) -> bool,
    pub mm_delete_lobby_data:
        Option<unsafe extern "C" fn(*mut c_void, u64, *const c_char) -> bool>,
    pub mm_get_lobby_data_count: Option<unsafe extern "C" fn(*mut c_void, u64) -> i32>,
    pub mm_get_lobby_data_by_index: Option<
        unsafe extern "C" fn(
            *mut c_void,
            u64,
            i32,
            *mut c_char,
            i32,
            *mut c_char,
            i32,
        ) -> bool,
    >,

    // ISteamNetworkingMessages
    pub net_send_message_to_user: unsafe extern "C" fn(
        *mut c_void,
        *const SteamNetworkingIdentity,
        *const c_void,
        u32,
        i32,
        i32,
    ) -> i32,
    pub net_receive_messages_on_channel: unsafe extern "C" fn(
        *mut c_void,
        i32,
        *mut *mut SteamNetworkingMessageT,
        i32,
    ) -> i32,
    pub net_accept_session_with_user:
        unsafe extern "C" fn(*mut c_void, *const SteamNetworkingIdentity) -> bool,
    pub net_close_session_with_user:
        unsafe extern "C" fn(*mut c_void, *const SteamNetworkingIdentity) -> bool,

    // ISteamNetworkingUtils
    pub net_utils_init_relay_network_access: Option<unsafe extern "C" fn(*mut c_void)>,
    pub net_utils_get_relay_network_status:
        Option<unsafe extern "C" fn(*mut c_void, *mut c_void) -> i32>,
    pub net_utils_set_cb_session_request:
        Option<unsafe extern "C" fn(*mut c_void, Option<FnMessagesSessionRequest>) -> bool>,
    pub net_utils_set_cb_session_failed:
        Option<unsafe extern "C" fn(*mut c_void, Option<FnMessagesSessionFailed>) -> bool>,

    // Identity and message helpers
    pub identity_clear: unsafe extern "C" fn(*mut SteamNetworkingIdentity),
    pub identity_set_steam_id64: unsafe extern "C" fn(*mut SteamNetworkingIdentity, u64),
    pub identity_get_steam_id64: unsafe extern "C" fn(*const SteamNetworkingIdentity) -> u64,
    pub message_release: unsafe extern "C" fn(*mut SteamNetworkingMessageT),
}

// SAFETY: Function pointers into the loaded `steam_api64.dll` image are
// immutable process-wide code addresses.
unsafe impl Send for SteamFnTable {}
unsafe impl Sync for SteamFnTable {}

/// Outcome of attempting to attach to the already-loaded `steam_api64.dll`.
#[derive(Clone)]
pub enum AttachOutcome {
    Attached(Box<SteamFnTable>),
    DllNotLoaded,
    MissingExport(&'static str),
    UnsupportedPlatform,
}

#[cfg(windows)]
mod win {
    use super::*;
    use std::mem::transmute_copy;
    use windows_sys::Win32::Foundation::HMODULE;
    use windows_sys::Win32::System::LibraryLoader::{GetModuleHandleA, GetProcAddress};

    unsafe fn resolve_opt<F: Copy>(module: HMODULE, name: &'static [u8]) -> Option<F> {
        let proc = GetProcAddress(module, name.as_ptr())?;
        let raw = proc as usize;
        Some(transmute_copy::<usize, F>(&raw))
    }

    unsafe fn resolve_any<F: Copy>(module: HMODULE, names: &[&'static [u8]]) -> Option<F> {
        for &name in names {
            if let Some(f) = resolve_opt(module, name) {
                return Some(f);
            }
        }
        None
    }

    pub fn attach_loaded_dll() -> AttachOutcome {
        // SAFETY: `GetModuleHandleA` only inspects modules already loaded in
        // this process; it never loads or initializes `steam_api64.dll`.
        let module = unsafe { GetModuleHandleA(b"steam_api64.dll\0".as_ptr()) };
        if module.is_null() {
            return AttachOutcome::DllNotLoaded;
        }

        macro_rules! req {
            ($name:literal) => {
                match unsafe { resolve_opt(module, concat!($name, "\0").as_bytes()) } {
                    Some(f) => f,
                    None => return AttachOutcome::MissingExport($name),
                }
            };
        }

        macro_rules! req_any {
            ($label:literal, [$($name:literal),+ $(,)?]) => {
                match unsafe { resolve_any(module, &[$(concat!($name, "\0").as_bytes()),+]) } {
                    Some(f) => f,
                    None => return AttachOutcome::MissingExport($label),
                }
            };
        }

        let table = SteamFnTable {
            is_steam_running: unsafe { resolve_opt(module, b"SteamAPI_IsSteamRunning\0") },
            get_hsteam_pipe: req!("SteamAPI_GetHSteamPipe"),
            get_hsteam_user: req!("SteamAPI_GetHSteamUser"),

            steam_user: req_any!(
                "SteamAPI_SteamUser_v*",
                [
                    "SteamAPI_SteamUser_v023",
                    "SteamAPI_SteamUser_v024",
                    "SteamAPI_SteamUser_v022",
                    "SteamAPI_SteamUser_v021"
                ]
            ),
            steam_utils: req_any!(
                "SteamAPI_SteamUtils_v*",
                [
                    "SteamAPI_SteamUtils_v010",
                    "SteamAPI_SteamUtils_v011",
                    "SteamAPI_SteamUtils_v009"
                ]
            ),
            steam_friends: req_any!(
                "SteamAPI_SteamFriends_v*",
                [
                    "SteamAPI_SteamFriends_v018",
                    "SteamAPI_SteamFriends_v019",
                    "SteamAPI_SteamFriends_v017"
                ]
            ),
            steam_matchmaking: req_any!(
                "SteamAPI_SteamMatchmaking_v*",
                [
                    "SteamAPI_SteamMatchmaking_v009",
                    "SteamAPI_SteamMatchmaking_v010"
                ]
            ),
            steam_networking_messages: req_any!(
                "SteamAPI_SteamNetworkingMessages_SteamAPI_v*",
                [
                    "SteamAPI_SteamNetworkingMessages_SteamAPI_v002",
                    "SteamAPI_SteamNetworkingMessages_SteamAPI_v003"
                ]
            ),
            steam_networking_utils: unsafe {
                resolve_any(
                    module,
                    &[
                        b"SteamAPI_SteamNetworkingUtils_SteamAPI_v004\0",
                        b"SteamAPI_SteamNetworkingUtils_SteamAPI_v005\0",
                        b"SteamAPI_SteamNetworkingUtils_SteamAPI_v003\0",
                    ],
                )
            },

            user_b_logged_on: req!("SteamAPI_ISteamUser_BLoggedOn"),
            user_get_steam_id: req!("SteamAPI_ISteamUser_GetSteamID"),

            utils_get_app_id: unsafe { resolve_opt(module, b"SteamAPI_ISteamUtils_GetAppID\0") },
            utils_is_overlay_enabled: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamUtils_IsOverlayEnabled\0")
            },
            utils_is_api_call_completed: req!("SteamAPI_ISteamUtils_IsAPICallCompleted"),
            utils_get_api_call_result: req!("SteamAPI_ISteamUtils_GetAPICallResult"),

            friends_get_persona_name: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamFriends_GetPersonaName\0")
            },
            friends_get_friend_persona_name: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamFriends_GetFriendPersonaName\0")
            },
            friends_activate_overlay_invite_dialog: unsafe {
                resolve_opt(
                    module,
                    b"SteamAPI_ISteamFriends_ActivateGameOverlayInviteDialog\0",
                )
            },

            mm_create_lobby: req!("SteamAPI_ISteamMatchmaking_CreateLobby"),
            mm_join_lobby: req!("SteamAPI_ISteamMatchmaking_JoinLobby"),
            mm_leave_lobby: req!("SteamAPI_ISteamMatchmaking_LeaveLobby"),
            mm_get_num_lobby_members: req!("SteamAPI_ISteamMatchmaking_GetNumLobbyMembers"),
            mm_get_lobby_member_by_index: req!("SteamAPI_ISteamMatchmaking_GetLobbyMemberByIndex"),
            mm_get_lobby_owner: req!("SteamAPI_ISteamMatchmaking_GetLobbyOwner"),
            mm_get_lobby_data: req!("SteamAPI_ISteamMatchmaking_GetLobbyData"),
            mm_set_lobby_data: req!("SteamAPI_ISteamMatchmaking_SetLobbyData"),
            mm_delete_lobby_data: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamMatchmaking_DeleteLobbyData\0")
            },
            mm_get_lobby_data_count: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamMatchmaking_GetLobbyDataCount\0")
            },
            mm_get_lobby_data_by_index: unsafe {
                resolve_opt(module, b"SteamAPI_ISteamMatchmaking_GetLobbyDataByIndex\0")
            },

            net_send_message_to_user: req!("SteamAPI_ISteamNetworkingMessages_SendMessageToUser"),
            net_receive_messages_on_channel: req!(
                "SteamAPI_ISteamNetworkingMessages_ReceiveMessagesOnChannel"
            ),
            net_accept_session_with_user: req!(
                "SteamAPI_ISteamNetworkingMessages_AcceptSessionWithUser"
            ),
            net_close_session_with_user: req!(
                "SteamAPI_ISteamNetworkingMessages_CloseSessionWithUser"
            ),

            net_utils_init_relay_network_access: unsafe {
                resolve_opt(
                    module,
                    b"SteamAPI_ISteamNetworkingUtils_InitRelayNetworkAccess\0",
                )
            },
            net_utils_get_relay_network_status: unsafe {
                resolve_opt(
                    module,
                    b"SteamAPI_ISteamNetworkingUtils_GetRelayNetworkStatus\0",
                )
            },
            net_utils_set_cb_session_request: unsafe {
                resolve_opt(
                    module,
                    b"SteamAPI_ISteamNetworkingUtils_SetGlobalCallback_MessagesSessionRequest\0",
                )
            },
            net_utils_set_cb_session_failed: unsafe {
                resolve_opt(
                    module,
                    b"SteamAPI_ISteamNetworkingUtils_SetGlobalCallback_MessagesSessionFailed\0",
                )
            },

            identity_clear: req!("SteamAPI_SteamNetworkingIdentity_Clear"),
            identity_set_steam_id64: req!("SteamAPI_SteamNetworkingIdentity_SetSteamID64"),
            identity_get_steam_id64: req!("SteamAPI_SteamNetworkingIdentity_GetSteamID64"),
            message_release: req!("SteamAPI_SteamNetworkingMessage_t_Release"),
        };

        AttachOutcome::Attached(Box::new(table))
    }
}

/// Probe the current process for an already-loaded `steam_api64.dll`.
pub fn attach_loaded_dll() -> AttachOutcome {
    #[cfg(windows)]
    {
        win::attach_loaded_dll()
    }
    #[cfg(not(windows))]
    {
        AttachOutcome::UnsupportedPlatform
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::mem::{offset_of, size_of};

    #[test]
    fn steam_abi_struct_layouts_match_v164_win64() {
        assert_eq!(size_of::<LobbyCreatedT>(), 16);
        assert_eq!(offset_of!(LobbyCreatedT, m_e_result), 0);
        assert_eq!(offset_of!(LobbyCreatedT, m_ul_steam_id_lobby), 8);

        assert_eq!(size_of::<LobbyEnterT>(), 24);
        assert_eq!(offset_of!(LobbyEnterT, m_ul_steam_id_lobby), 0);
        assert_eq!(offset_of!(LobbyEnterT, m_rgf_chat_permissions), 8);
        assert_eq!(offset_of!(LobbyEnterT, m_b_locked), 12);
        assert_eq!(offset_of!(LobbyEnterT, m_e_chat_room_enter_response), 16);

        assert_eq!(size_of::<SteamNetworkingIdentity>(), 136);

        assert_eq!(offset_of!(SteamNetworkingMessageT, m_p_data), 0x00);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_cb_size), 0x08);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_conn), 0x0C);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_identity_peer), 0x10);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_n_conn_user_data), 0x98);
        assert_eq!(
            offset_of!(SteamNetworkingMessageT, m_usec_time_received),
            0xA0
        );
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_n_message_number), 0xA8);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_pfn_free_data), 0xB0);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_pfn_release), 0xB8);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_n_channel), 0xC0);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_n_flags), 0xC4);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_n_user_data), 0xC8);
        assert_eq!(offset_of!(SteamNetworkingMessageT, m_idx_lane), 0xD0);
        assert_eq!(size_of::<SteamNetworkingMessageT>(), 0xD8);
    }
}
