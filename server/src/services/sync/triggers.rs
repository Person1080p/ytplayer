//! The change-tracking triggers (SYNC.md §2.3), generated from one spec table.

use super::ALLOWED_SETTINGS;

/// Bump when the SQL below changes: the next start drops and recreates every trigger.
pub const VERSION: &str = "1";
pub const VERSION_KEY: &str = "sync.triggers_version";

/// Server clock in unix milliseconds.
const NOW_MS: &str = "CAST((julianday('now') - 2440587.5) * 86400000.0 AS INTEGER)";

struct Spec {
    name: &'static str,
    table: &'static str,
    event: &'static str,
    when: &'static str,
    entity: &'static str,
    /// Key expression, `{R}` is NEW or OLD.
    key: &'static str,
    deleted: u8,
    /// Optional `FROM` clause and row condition (`{R}` as above).
    from: &'static str,
    cond: &'static str,
}

const LIKED_KEY: &str = "{R}.provider || char(31) || {R}.provider_id";
const HISTORY_KEY: &str = "{R}.profile || char(31) || {R}.video_id || char(31) || {R}.played_at";

const fn spec(
    name: &'static str,
    table: &'static str,
    event: &'static str,
    when: &'static str,
    entity: &'static str,
    key: &'static str,
    deleted: u8,
) -> Spec {
    Spec { name, table, event, when, entity, key, deleted, from: "", cond: "1" }
}

fn specs() -> Vec<Spec> {
    let allow = allow_list();
    let leak = |s: String| -> &'static str { Box::leak(s.into_boxed_str()) };
    let set_i = leak(format!("NEW.key IN {allow}"));
    let set_u = leak(format!("NEW.key IN {allow} AND OLD.value IS NOT NEW.value"));
    let set_d = leak(format!("OLD.key IN {allow}"));
    vec![
        spec("liked_ai", "liked", "INSERT", "1", "liked", LIKED_KEY, 0),
        spec(
            "liked_au",
            "liked",
            "UPDATE",
            "OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.album IS NOT NEW.album OR OLD.duration IS NOT NEW.duration OR OLD.video_id IS NOT NEW.video_id OR OLD.status IS NOT NEW.status OR OLD.added_at IS NOT NEW.added_at",
            "liked",
            LIKED_KEY,
            0,
        ),
        spec("liked_ad", "liked", "DELETE", "1", "liked", LIKED_KEY, 1),
        spec("playlists_ai", "playlists", "INSERT", "NEW.uid IS NOT NULL", "playlist", "{R}.uid", 0),
        spec(
            "playlists_au",
            "playlists",
            "UPDATE",
            "NEW.uid IS NOT NULL AND (OLD.uid IS NOT NEW.uid OR OLD.name IS NOT NEW.name OR OLD.updated_at IS NOT NEW.updated_at OR OLD.created_at IS NOT NEW.created_at)",
            "playlist",
            "{R}.uid",
            0,
        ),
        spec("playlists_ad", "playlists", "DELETE", "OLD.uid IS NOT NULL", "playlist", "{R}.uid", 1),
        Spec { from: "FROM playlists p", cond: "p.id = NEW.playlist_id", ..spec("items_ai", "playlist_items", "INSERT", "1", "playlist", "p.uid", 0) },
        Spec { from: "FROM playlists p", cond: "p.id = OLD.playlist_id", ..spec("items_ad", "playlist_items", "DELETE", "1", "playlist", "p.uid", 0) },
        spec("linked_ai", "linked_playlists", "INSERT", "1", "linked", "{R}.id", 0),
        spec(
            "linked_au",
            "linked_playlists",
            "UPDATE",
            "OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.added_at IS NOT NEW.added_at",
            "linked",
            "{R}.id",
            0,
        ),
        spec("linked_ad", "linked_playlists", "DELETE", "1", "linked", "{R}.id", 1),
        spec("spotify_ai", "spotify_playlists", "INSERT", "1", "spotify", "{R}.id", 0),
        spec(
            "spotify_au",
            "spotify_playlists",
            "UPDATE",
            "OLD.data IS NOT NEW.data OR OLD.name IS NOT NEW.name OR OLD.owner IS NOT NEW.owner OR OLD.thumbnail IS NOT NEW.thumbnail",
            "spotify",
            "{R}.id",
            0,
        ),
        spec("spotify_ad", "spotify_playlists", "DELETE", "1", "spotify", "{R}.id", 1),
        spec("history_ai", "history", "INSERT", "1", "history", HISTORY_KEY, 0),
        spec("history_ad", "history", "DELETE", "1", "history", HISTORY_KEY, 1),
        spec("settings_ai", "settings", "INSERT", set_i, "setting", "{R}.key", 0),
        spec("settings_au", "settings", "UPDATE", set_u, "setting", "{R}.key", 0),
        spec("settings_ad", "settings", "DELETE", set_d, "setting", "{R}.key", 1),
    ]
}

/// The allowlist as an SQL tuple.
pub fn allow_list() -> String {
    let items: Vec<String> = ALLOWED_SETTINGS.iter().map(|k| format!("'{k}'")).collect();
    format!("({})", items.join(","))
}

fn render(s: &Spec) -> String {
    let r = if s.event == "DELETE" { "OLD" } else { "NEW" };
    let key = s.key.replace("{R}", r);
    let cond = s.cond.replace("{R}", r);
    format!(
        "CREATE TRIGGER IF NOT EXISTS sync_{name} AFTER {event} ON {table}\n\
         WHEN (SELECT muted FROM sync_counter WHERE id = 1) = 0 AND ({when})\n\
         BEGIN\n\
           UPDATE sync_counter SET seq = seq + 1 WHERE id = 1;\n\
           INSERT INTO sync_index(entity, key, seq, changed_at, deleted)\n\
           SELECT '{entity}', {key}, (SELECT seq FROM sync_counter WHERE id = 1), {now}, {del}\n\
           {from} WHERE ({cond}) AND {key} IS NOT NULL\n\
           ON CONFLICT(entity, key) DO UPDATE SET\n\
             seq        = excluded.seq,\n\
             changed_at = MAX(excluded.changed_at, sync_index.changed_at + 1),\n\
             deleted    = excluded.deleted\n\
             , origin = '';\n\
         END;",
        name = s.name,
        event = s.event,
        table = s.table,
        when = s.when,
        entity = s.entity,
        now = NOW_MS,
        del = s.deleted,
        from = s.from,
    )
}

const UID_TRIGGER: &str = "CREATE TRIGGER IF NOT EXISTS playlists_uid AFTER INSERT ON playlists WHEN NEW.uid IS NULL\n\
    BEGIN UPDATE playlists SET uid = lower(hex(randomblob(16))) WHERE id = NEW.id; END;";

/// `DROP TRIGGER IF EXISTS` for every trigger this module creates.
pub fn drop_sql() -> String {
    let mut out: String = specs().iter().map(|s| format!("DROP TRIGGER IF EXISTS sync_{};\n", s.name)).collect();
    out.push_str("DROP TRIGGER IF EXISTS playlists_uid;\n");
    out
}

/// `CREATE TRIGGER` for every trigger.
pub fn create_sql() -> String {
    let mut out: String = specs().iter().map(|s| render(s) + "\n").collect();
    out.push_str(UID_TRIGGER);
    out.push('\n');
    out
}
