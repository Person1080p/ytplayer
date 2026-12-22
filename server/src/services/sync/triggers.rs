//! The change-tracking triggers (SYNC.md §2.3), generated from one spec table.

use super::ALLOWED_SETTINGS;

/// Bump when the SQL below changes: the next start drops and recreates every trigger.
pub const VERSION: &str = "2";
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
const PIN_KEY: &str = "{R}.kind || char(31) || COALESCE((SELECT uid FROM playlists WHERE CAST(id AS TEXT) = {R}.item_id AND {R}.kind = 'playlist'), {R}.item_id)";
const FILTER_KEY: &str = "{R}.kind || char(31) || {R}.target";
const FOLLOWED_KEY: &str = "COALESCE(NULLIF({R}.artist_key, ''), lower(trim({R}.name)))";
const SOURCE_MATCH_KEY: &str = "{R}.source || char(31) || {R}.video_id";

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
        Spec { from: "FROM playlists p", cond: "p.id = NEW.playlist_id", ..spec("playlist_meta_ai", "playlist_meta", "INSERT", "1", "playlist", "p.uid", 0) },
        Spec {
            from: "FROM playlists p",
            cond: "p.id = NEW.playlist_id",
            ..spec(
                "playlist_meta_au",
                "playlist_meta",
                "UPDATE",
                "OLD.folder_id IS NOT NEW.folder_id OR OLD.description IS NOT NEW.description OR OLD.cover_data IS NOT NEW.cover_data OR OLD.pinned IS NOT NEW.pinned OR OLD.pinned_at IS NOT NEW.pinned_at",
                "playlist",
                "p.uid",
                0,
            )
        },
        Spec { from: "FROM playlists p", cond: "p.id = OLD.playlist_id", ..spec("playlist_meta_ad", "playlist_meta", "DELETE", "1", "playlist", "p.uid", 0) },
        spec("playlist_folders_ai", "playlist_folders", "INSERT", "NEW.uid IS NOT NULL", "playlist_folder", "{R}.uid", 0),
        spec(
            "playlist_folders_au",
            "playlist_folders",
            "UPDATE",
            "NEW.uid IS NOT NULL AND (OLD.uid IS NOT NEW.uid OR OLD.name IS NOT NEW.name OR OLD.position IS NOT NEW.position OR OLD.created_at IS NOT NEW.created_at)",
            "playlist_folder",
            "{R}.uid",
            0,
        ),
        spec("playlist_folders_ad", "playlist_folders", "DELETE", "OLD.uid IS NOT NULL", "playlist_folder", "{R}.uid", 1),
        spec("pins_ai", "pinned_items", "INSERT", "1", "pin", PIN_KEY, 0),
        spec(
            "pins_au",
            "pinned_items",
            "UPDATE",
            "OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.pinned_at IS NOT NEW.pinned_at",
            "pin",
            PIN_KEY,
            0,
        ),
        spec("pins_ad", "pinned_items", "DELETE", "1", "pin", PIN_KEY, 1),
        spec("content_filters_ai", "content_filters", "INSERT", "1", "content_filter", FILTER_KEY, 0),
        spec(
            "content_filters_au",
            "content_filters",
            "UPDATE",
            "OLD.label IS NOT NEW.label OR OLD.created_at IS NOT NEW.created_at",
            "content_filter",
            FILTER_KEY,
            0,
        ),
        spec("content_filters_ad", "content_filters", "DELETE", "1", "content_filter", FILTER_KEY, 1),
        spec("followed_artists_ai", "followed_artists", "INSERT", "1", "followed_artist", FOLLOWED_KEY, 0),
        spec(
            "followed_artists_au",
            "followed_artists",
            "UPDATE",
            "OLD.channel_id IS NOT NEW.channel_id OR OLD.name IS NOT NEW.name OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.followed_at IS NOT NEW.followed_at OR OLD.last_checked IS NOT NEW.last_checked",
            "followed_artist",
            FOLLOWED_KEY,
            0,
        ),
        spec(
            "followed_artists_ad",
            "followed_artists",
            "DELETE",
            "NOT EXISTS (SELECT 1 FROM followed_artists f WHERE COALESCE(NULLIF(f.artist_key, ''), lower(trim(f.name))) = COALESCE(NULLIF(OLD.artist_key, ''), lower(trim(OLD.name))))",
            "followed_artist",
            FOLLOWED_KEY,
            1,
        ),
        spec("new_releases_ai", "new_releases", "INSERT", "1", "new_release", "{R}.id", 0),
        spec(
            "new_releases_au",
            "new_releases",
            "UPDATE",
            "OLD.artist_id IS NOT NEW.artist_id OR OLD.artist_name IS NOT NEW.artist_name OR OLD.title IS NOT NEW.title OR OLD.kind IS NOT NEW.kind OR OLD.year IS NOT NEW.year OR OLD.thumbnail IS NOT NEW.thumbnail OR OLD.browse_id IS NOT NEW.browse_id OR OLD.discovered_at IS NOT NEW.discovered_at OR OLD.seen IS NOT NEW.seen",
            "new_release",
            "{R}.id",
            0,
        ),
        spec("new_releases_ad", "new_releases", "DELETE", "1", "new_release", "{R}.id", 1),
        spec("search_history_ai", "search_history", "INSERT", "1", "search_history", "{R}.query", 0),
        spec(
            "search_history_au",
            "search_history",
            "UPDATE",
            "OLD.searched_at IS NOT NEW.searched_at",
            "search_history",
            "{R}.query",
            0,
        ),
        spec("search_history_ad", "search_history", "DELETE", "1", "search_history", "{R}.query", 1),
        spec("artwork_overrides_ai", "artwork_overrides", "INSERT", "1", "artwork_override", "{R}.video_id", 0),
        spec(
            "artwork_overrides_au",
            "artwork_overrides",
            "UPDATE",
            "OLD.mode IS NOT NEW.mode OR OLD.url IS NOT NEW.url OR OLD.source IS NOT NEW.source OR OLD.updated_at IS NOT NEW.updated_at",
            "artwork_override",
            "{R}.video_id",
            0,
        ),
        spec("artwork_overrides_ad", "artwork_overrides", "DELETE", "1", "artwork_override", "{R}.video_id", 1),
        spec("scrobble_playlists_ai", "scrobble_playlists", "INSERT", "1", "scrobble_playlist", "{R}.id", 0),
        spec(
            "scrobble_playlists_au",
            "scrobble_playlists",
            "UPDATE",
            "OLD.target_id IS NOT NEW.target_id OR OLD.source_id IS NOT NEW.source_id OR OLD.title IS NOT NEW.title OR OLD.subtitle IS NOT NEW.subtitle OR OLD.tracks_json IS NOT NEW.tracks_json OR OLD.synced_at IS NOT NEW.synced_at OR OLD.added_at IS NOT NEW.added_at",
            "scrobble_playlist",
            "{R}.id",
            0,
        ),
        spec("scrobble_playlists_ad", "scrobble_playlists", "DELETE", "1", "scrobble_playlist", "{R}.id", 1),
        spec("video_overrides_ai", "video_overrides", "INSERT", "1", "video_override", "{R}.video_id", 0),
        spec(
            "video_overrides_au",
            "video_overrides",
            "UPDATE",
            "OLD.target_id IS NOT NEW.target_id OR OLD.at IS NOT NEW.at",
            "video_override",
            "{R}.video_id",
            0,
        ),
        spec("video_overrides_ad", "video_overrides", "DELETE", "1", "video_override", "{R}.video_id", 1),
        spec("plex_matches_ai", "plex_matches", "INSERT", "NEW.manual = 1", "plex_match", "{R}.video_id", 0),
        spec(
            "plex_matches_au",
            "plex_matches",
            "UPDATE",
            "NEW.manual = 1 AND (OLD.manual IS NOT NEW.manual OR OLD.matched IS NOT NEW.matched OR OLD.rating_key IS NOT NEW.rating_key OR OLD.part_key IS NOT NEW.part_key OR OLD.codec IS NOT NEW.codec OR OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.checked_at IS NOT NEW.checked_at OR OLD.version IS NOT NEW.version)",
            "plex_match",
            "{R}.video_id",
            0,
        ),
        spec("plex_matches_au_unmanual", "plex_matches", "UPDATE", "OLD.manual = 1 AND NEW.manual = 0", "plex_match", "{R}.video_id", 1),
        spec("plex_matches_ad", "plex_matches", "DELETE", "OLD.manual = 1", "plex_match", "{R}.video_id", 1),
        spec("source_matches_ai", "source_matches", "INSERT", "NEW.manual = 1", "source_match", SOURCE_MATCH_KEY, 0),
        spec(
            "source_matches_au",
            "source_matches",
            "UPDATE",
            "NEW.manual = 1 AND (OLD.manual IS NOT NEW.manual OR OLD.matched IS NOT NEW.matched OR OLD.item_id IS NOT NEW.item_id OR OLD.codec IS NOT NEW.codec OR OLD.title IS NOT NEW.title OR OLD.artist IS NOT NEW.artist OR OLD.checked_at IS NOT NEW.checked_at OR OLD.version IS NOT NEW.version)",
            "source_match",
            SOURCE_MATCH_KEY,
            0,
        ),
        spec("source_matches_au_unmanual", "source_matches", "UPDATE", "OLD.manual = 1 AND NEW.manual = 0", "source_match", SOURCE_MATCH_KEY, 1),
        spec("source_matches_ad", "source_matches", "DELETE", "OLD.manual = 1", "source_match", SOURCE_MATCH_KEY, 1),
        spec("missing_audio_ai", "missing_audio", "INSERT", "1", "missing_audio", "{R}.video_id", 0),
        spec(
            "missing_audio_au",
            "missing_audio",
            "UPDATE",
            "OLD.reason IS NOT NEW.reason OR OLD.at IS NOT NEW.at",
            "missing_audio",
            "{R}.video_id",
            0,
        ),
        spec("missing_audio_ad", "missing_audio", "DELETE", "1", "missing_audio", "{R}.video_id", 1),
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

const FOLDER_UID_TRIGGER: &str = "CREATE TRIGGER IF NOT EXISTS playlist_folders_uid AFTER INSERT ON playlist_folders WHEN NEW.uid IS NULL\n\
    BEGIN UPDATE playlist_folders SET uid = lower(hex(randomblob(16))) WHERE id = NEW.id; END;";

const FOLLOWED_KEY_TRIGGER: &str = "CREATE TRIGGER IF NOT EXISTS followed_artists_key_fill AFTER INSERT ON followed_artists WHEN NEW.artist_key IS NULL OR NEW.artist_key = ''\n\
    BEGIN UPDATE followed_artists SET artist_key = lower(trim(NEW.name)) WHERE channel_id = NEW.channel_id; END;";

/// Total triggers installed (sync triggers + helper triggers).
#[cfg(test)]
pub fn trigger_count() -> usize {
    specs().len() + 3
}

/// `DROP TRIGGER IF EXISTS` for every trigger this module creates.
pub fn drop_sql() -> String {
    let mut out: String = specs().iter().map(|s| format!("DROP TRIGGER IF EXISTS sync_{};\n", s.name)).collect();
    out.push_str("DROP TRIGGER IF EXISTS playlists_uid;\n");
    out.push_str("DROP TRIGGER IF EXISTS playlist_folders_uid;\n");
    out.push_str("DROP TRIGGER IF EXISTS followed_artists_key_fill;\n");
    out
}

/// `CREATE TRIGGER` for every trigger.
pub fn create_sql() -> String {
    let mut out: String = specs().iter().map(|s| render(s) + "\n").collect();
    out.push_str(UID_TRIGGER);
    out.push('\n');
    out.push_str(FOLDER_UID_TRIGGER);
    out.push('\n');
    out.push_str(FOLLOWED_KEY_TRIGGER);
    out.push('\n');
    out
}
