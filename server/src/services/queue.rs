//! Server-side play queue, shared by every connected device and persisted across restarts.

use serde::{Deserialize, Serialize};

use crate::{db::Db, models::Track, services::profile};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct QueueItem {
    pub uid: String,
    pub track: Track,
    /// Added automatically by autoplay/radio rather than by the user.
    #[serde(default)]
    pub auto: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Queue {
    pub items: Vec<QueueItem>,
    pub index: usize,
    pub autoplay: bool,
    /// "off" | "all" | "one"
    #[serde(default = "default_repeat_mode")]
    pub repeat_mode: String,
    /// Bumped on every change so clients can ignore stale updates.
    #[serde(default)]
    pub version: u64,
    /// Which profile this queue belongs to.
    #[serde(default = "main_profile")]
    pub profile: String,
}

fn default_repeat_mode() -> String {
    "off".to_string()
}

fn main_profile() -> String {
    profile::MAIN.to_string()
}

impl Default for Queue {
    fn default() -> Self {
        Self { items: vec![], index: 0, autoplay: true, repeat_mode: default_repeat_mode(), version: 0, profile: main_profile() }
    }
}

#[derive(Debug, Clone, Copy, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum InsertAt {
    /// Right after the current track.
    Next,
    /// After the current track *and* after any other "play next" items — i.e. before auto items.
    #[default]
    End,
    /// Replace the current track and start playing immediately.
    Now,
}

fn item(track: Track, auto: bool) -> QueueItem {
    QueueItem { uid: uuid::Uuid::new_v4().simple().to_string()[..12].to_string(), track, auto }
}

impl Queue {
    /// Load the active profile's queue.
    pub async fn load(db: &Db) -> Self {
        let p = db.active_profile().await;
        Self::load_profile(db, &p).await
    }

    pub async fn load_profile(db: &Db, profile_name: &str) -> Self {
        let mut q: Self = db
            .get_setting(&profile::queue_key(profile_name))
            .await
            .ok()
            .flatten()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        q.profile = profile_name.to_string();
        if let Ok(Some(mode)) = db.get_setting(&format!("queue.repeat.{profile_name}")).await {
            if matches!(mode.as_str(), "off" | "all" | "one") {
                q.repeat_mode = mode;
            }
        }
        if !matches!(q.repeat_mode.as_str(), "off" | "all" | "one") {
            q.repeat_mode = default_repeat_mode();
        }
        q
    }

    pub async fn save(&mut self, db: &Db) -> anyhow::Result<()> {
        self.version += 1;
        db.set_setting(&format!("queue.repeat.{}", self.profile), &self.repeat_mode).await?;
        db.set_setting(&profile::queue_key(&self.profile), &serde_json::to_string(self)?).await
    }

    pub fn current(&self) -> Option<&QueueItem> {
        self.items.get(self.index)
    }

    pub fn set_repeat_mode(&mut self, mode: &str) -> Result<(), &'static str> {
        match mode {
            "off" | "all" | "one" => {
                self.repeat_mode = mode.to_string();
                Ok(())
            }
            _ => Err("repeat mode must be off, all, or one"),
        }
    }

    /// Next queue index when advancing naturally from the current track, respecting `repeat_mode`.
    #[allow(dead_code)]
    pub fn next_index(&self) -> Option<usize> {
        if self.items.is_empty() {
            return None;
        }
        match self.repeat_mode.as_str() {
            "one" => Some(self.index.min(self.items.len() - 1)),
            "all" => Some((self.index + 1) % self.items.len()),
            _ => (self.index + 1 < self.items.len()).then_some(self.index + 1),
        }
    }

    pub fn remaining(&self) -> usize {
        self.items.len().saturating_sub(self.index + 1)
    }

    pub fn add(&mut self, tracks: Vec<Track>, at: InsertAt) {
        if tracks.is_empty() {
            return;
        }
        let new: Vec<QueueItem> = tracks.into_iter().map(|t| item(t, false)).collect();
        if self.items.is_empty() {
            self.items = new;
            self.index = 0;
            return;
        }
        match at {
            InsertAt::Next => {
                let pos = (self.index + 1).min(self.items.len());
                self.items.splice(pos..pos, new);
            }
            InsertAt::Now => {
                let pos = (self.index + 1).min(self.items.len());
                self.items.splice(pos..pos, new);
                self.index = pos;
            }
            InsertAt::End => {
                // User-added tracks go before the auto-generated tail.
                let mut pos = self.items.len();
                while pos > self.index + 1 && self.items[pos - 1].auto {
                    pos -= 1;
                }
                self.items.splice(pos..pos, new);
            }
        }
    }

    pub fn replace(&mut self, tracks: Vec<Track>, index: usize) {
        self.items = tracks.into_iter().map(|t| item(t, false)).collect();
        self.index = index.min(self.items.len().saturating_sub(1));
    }

    /// Preserve items `0..=index` (including the current item's `uid`) and replace everything
    /// after `index` with `upcoming`, skipping the first item if it matches the current track.
    pub fn replace_upcoming(&mut self, mut upcoming: Vec<Track>) {
        if self.items.is_empty() {
            self.replace(upcoming, 0);
            return;
        }
        let cur_id = self.items[self.index].track.video_id.clone();
        self.items.truncate(self.index + 1);
        if upcoming.first().is_some_and(|t| t.video_id == cur_id) {
            upcoming.remove(0);
        }
        self.items.extend(upcoming.into_iter().map(|t| item(t, false)));
    }

    pub fn append_auto(&mut self, tracks: Vec<Track>) {
        let existing: std::collections::HashSet<_> = self.items.iter().map(|i| i.track.video_id.clone()).collect();
        self.items.extend(tracks.into_iter().filter(|t| !existing.contains(&t.video_id)).map(|t| item(t, true)));
    }

    pub fn move_item(&mut self, from: usize, to: usize) {
        if from >= self.items.len() || to >= self.items.len() || from == to {
            return;
        }
        let it = self.items.remove(from);
        self.items.insert(to, it);
        // Keep the playing track playing.
        if self.index == from {
            self.index = to;
        } else if from < self.index && to >= self.index {
            self.index -= 1;
        } else if from > self.index && to <= self.index {
            self.index += 1;
        }
    }

    pub fn remove(&mut self, uid: &str) {
        let Some(pos) = self.items.iter().position(|i| i.uid == uid) else { return };
        self.items.remove(pos);
        if pos < self.index {
            self.index -= 1;
        }
        if self.index >= self.items.len() {
            self.index = self.items.len().saturating_sub(1);
        }
    }

    /// Drop everything except the current track.
    pub fn clear_upcoming(&mut self) {
        self.items.truncate(self.index + 1);
    }

    pub fn clear(&mut self) {
        self.items.clear();
        self.index = 0;
    }

    pub fn shuffle_upcoming(&mut self) {
        use rand::seq::SliceRandom;
        let start = (self.index + 1).min(self.items.len());
        self.items[start..].shuffle(&mut rand::thread_rng());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn t(id: &str) -> Track {
        Track { video_id: id.into(), title: id.into(), artist: String::new(), album: None, duration: None, thumbnail: None }
    }
    fn ids(q: &Queue) -> Vec<&str> {
        q.items.iter().map(|i| i.track.video_id.as_str()).collect()
    }

    #[test]
    fn insert_positions() {
        let mut q = Queue::default();
        q.add(vec![t("a"), t("b")], InsertAt::End);
        q.append_auto(vec![t("r1"), t("r2")]);
        q.add(vec![t("c")], InsertAt::End);
        assert_eq!(ids(&q), ["a", "b", "c", "r1", "r2"]);
        q.add(vec![t("n")], InsertAt::Next);
        assert_eq!(ids(&q), ["a", "n", "b", "c", "r1", "r2"]);
        q.add(vec![t("now")], InsertAt::Now);
        assert_eq!(q.current().unwrap().track.video_id, "now");
    }

    #[test]
    fn move_keeps_current() {
        let mut q = Queue::default();
        q.add(vec![t("a"), t("b"), t("c")], InsertAt::End);
        q.index = 1;
        q.move_item(2, 0);
        assert_eq!(ids(&q), ["c", "a", "b"]);
        assert_eq!(q.current().unwrap().track.video_id, "b");
    }

    #[test]
    fn replace_upcoming_preserves_current_uid() {
        let mut q = Queue::default();
        q.add(vec![t("a"), t("b"), t("c")], InsertAt::End);
        q.index = 1;
        let orig_uid = q.current().unwrap().uid.clone();
        q.replace_upcoming(vec![t("b"), t("r1"), t("r2")]);
        assert_eq!(ids(&q), ["a", "b", "r1", "r2"]);
        assert_eq!(q.index, 1);
        assert_eq!(q.current().unwrap().uid, orig_uid);
    }

    #[test]
    fn repeat_mode_next_index() {
        let mut q = Queue::default();
        q.add(vec![t("a"), t("b")], InsertAt::End);
        q.index = 1;
        assert_eq!(q.next_index(), None);
        q.set_repeat_mode("all").unwrap();
        assert_eq!(q.next_index(), Some(0));
        q.set_repeat_mode("one").unwrap();
        assert_eq!(q.next_index(), Some(1));
        assert!(q.set_repeat_mode("invalid").is_err());
    }
}
