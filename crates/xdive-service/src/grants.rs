//! Permissions belong to a connection. Transport, display name and participant kind confer none.
use crate::state::ServiceState;
use std::collections::{HashMap, HashSet};
use std::sync::RwLock;

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Grant {
    AnswerQuestions,
    ManageRoom,
    EditLists,
    RunTours,
    ManageShortcuts,
    ManageCall,
    PublishScreen,
    SeeWorkingFolders,
    OpenTurns,
    KeepInRoom,
}

#[derive(Default)]
pub struct GrantSet {
    permissions: RwLock<HashMap<String, HashSet<Grant>>>,
    turns: RwLock<HashMap<String, (String, u64)>>,
}

impl GrantSet {
    pub(crate) fn has_permissions(&self, id: &str) -> bool {
        self.permissions.read().map_or(true, |all| all.contains_key(id))
    }

    /// Replace, never accumulate. An empty set revokes the whole connection.
    pub fn set(&self, connection: &str, grants: HashSet<Grant>) {
        let mut all = self.permissions.write().unwrap_or_else(|e| e.into_inner());
        if grants.is_empty() {
            all.remove(connection);
        } else {
            all.insert(connection.to_owned(), grants);
        }
    }
}

pub struct UserSession<'a> {
    pub connection: Option<&'a str>,
    grants: &'a GrantSet,
}

impl UserSession<'_> {
    pub fn may(&self, grant: Grant) -> bool {
        self.connection.is_none_or(|id| {
            self.grants
                .permissions
                .read()
                .is_ok_and(|all| all.get(id).is_some_and(|set| set.contains(&grant)))
        })
    }
}

/// None is reserved for calls made by the service or the verified owner app.
/// At ingress even an unnamed external participant receives a connection identifier.
pub fn resolve_user_session<'a>(
    state: &'a ServiceState,
    client: Option<&'a str>,
) -> UserSession<'a> {
    UserSession {
        connection: client,
        grants: &state.grants,
    }
}

/// A child process speaks for one participant for the lifetime of a single turn.
pub(crate) struct Turn {
    pub connection: String,
    grants: std::sync::Arc<GrantSet>,
}

impl GrantSet {
    pub(crate) fn for_turn(self: &std::sync::Arc<Self>, id: &str, number: u64) -> Turn {
        let connection = format!("turn:{}", crate::surfaces_party::random_hex(24));
        self.turns
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .insert(connection.clone(), (id.to_owned(), number));
        Turn {
            connection,
            grants: self.clone(),
        }
    }

    /// Dropping the child takes the write lock, so expiry cannot split this
    /// check from the nonblocking command send.
    pub(crate) fn while_connected<T>(&self, id: &str, number: u64, send: impl FnOnce() -> T) -> Result<T, crate::state::ServiceError> {
        if let Ok(turns) = self.turns.read() {
            if turns.get(id).is_some_and(|(_, n)| *n == number) { return Ok(send()); }
        }
        Err(crate::state::ServiceError::Forbidden("This connection is no longer active.".into()))
    }

    pub(crate) fn turn(&self, id: &str) -> Option<(String, u64)> {
        self.turns.read().ok()?.get(id).cloned()
    }
}

impl Drop for Turn {
    fn drop(&mut self) {
        self.grants
            .turns
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .remove(&self.connection);
    }
}
