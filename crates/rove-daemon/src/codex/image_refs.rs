use super::{Actor, CodexError};
use percent_encoding::percent_decode_str;
use pulldown_cmark::{Event, Parser, Tag};
use rove_core::workbench::{MessageContent, WorkItem};
use sha2::{Digest, Sha256};
use std::collections::VecDeque;

const LIMIT: usize = 128;
const PREFIX: &str = "/mnt/data/";

/// A history page is not part of the live item window. Keep only digests of
/// explicit sandbox image references, never the page or the image bytes.
#[derive(Default)]
pub(super) struct ImageRefs(VecDeque<[u8; 32]>);

impl ImageRefs {
    pub(super) fn observe(&mut self, item: &WorkItem) {
        if item.kind != "assistant" || item.status != "completed" || !item.text.contains(PREFIX) {
            return;
        }
        for event in Parser::new(&item.text) {
            let Event::Start(Tag::Image { dest_url, .. } | Tag::Link { dest_url, .. }) = event
            else {
                continue;
            };
            let Some(url) = dest_url.strip_prefix("sandbox:/mnt/data/") else {
                continue;
            };
            let relative = url.split(['?', '#']).next().unwrap_or_default();
            let Ok(relative) = percent_decode_str(relative).decode_utf8() else {
                continue;
            };
            if relative.is_empty() || crate::files::validate_relative(&relative).is_err() {
                continue;
            }
            let key: [u8; 32] = Sha256::digest(relative.as_bytes()).into();
            if let Some(pos) = self.0.iter().position(|entry| *entry == key) {
                self.0.remove(pos);
            } else if self.0.len() == LIMIT {
                self.0.pop_front();
            }
            self.0.push_back(key);
        }
    }

    fn allows(&self, path: &str) -> bool {
        path.strip_prefix(PREFIX).is_some_and(|relative| {
            let key: [u8; 32] = Sha256::digest(relative.as_bytes()).into();
            self.0.contains(&key)
        })
    }
}

impl Actor {
    pub(super) fn media_scope(&self, id: &str, path: &str) -> Result<(String, bool), CodexError> {
        let task = self.tasks.get(id).ok_or(CodexError::NotFound)?;
        let declared = self
            .image_refs
            .get(id)
            .is_some_and(|refs| refs.allows(path))
            || task
                .items
                .iter()
                .flat_map(|item| &item.content)
                .any(|part| matches!(part, MessageContent::Image { source } if source == path));
        Ok((task.workspace.path.clone(), declared))
    }
}
