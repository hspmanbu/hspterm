//! One ephemeral image operation per terminal, sharing transfer admission and
//! bandwidth limits. Child channels remain owned until actual cleanup succeeds.
use anyhow::{Result, bail};
use hspterm_ssh_core::{ManagedSession, SessionPhase};
use parking_lot::Mutex;
use rand::RngCore;
use std::{
    path::{Path, PathBuf},
    sync::atomic::{AtomicBool, Ordering},
};
use tokio_util::sync::CancellationToken;

struct Progress {
    generation: u64,
    local: PathBuf,
    path: String,
    done: u64,
    total: u64,
}

struct Active {
    generation: u64,
    local: PathBuf,
    stop: CancellationToken,
}

#[derive(Default)]
pub(crate) struct Uploads {
    gate: tokio::sync::Mutex<()>,
    active: Mutex<Option<Active>>,
    channels: crate::transfer_channels::Channels,
    progress: Mutex<Option<Progress>>,
}
impl Uploads {
    pub(crate) fn progress(&self, generation: u64, local: &Path) -> String {
        match &*self.progress.lock() {
            Some(value) if value.generation == generation && value.local == local => {
                serde_json::json!({"path": value.path, "done": value.done, "total": value.total})
                    .to_string()
            }
            _ => "{}".to_owned(),
        }
    }

    pub(crate) async fn upload(
        &self,
        session: &ManagedSession,
        generation: u64,
        closing: &AtomicBool,
        local: &Path,
        target: Option<(&str, &str)>,
    ) -> Result<String> {
        let _gate = self.gate.lock().await;
        let stop = CancellationToken::new();
        {
            let mut active = self.active.lock();
            let state = session.status();
            if closing.load(Ordering::Acquire)
                || state.phase != SessionPhase::Connected
                || state.generation != generation
            {
                bail!(
                    "{}",
                    if target.is_some() {
                        "原文件粘贴会话已断开或改变，未上传"
                    } else {
                        "原图片粘贴会话已断开或改变，未上传"
                    }
                );
            }
            *active = Some(Active {
                generation,
                local: local.to_owned(),
                stop: stop.clone(),
            });
            self.progress.lock().take();
        }
        let mut states = session.subscribe();
        let changed = async {
            loop {
                let state = states.borrow_and_update().clone();
                if state.phase != SessionPhase::Connected || state.generation != generation {
                    break;
                }
                if states.changed().await.is_err() {
                    break;
                }
            }
        };
        let mut permit = None;
        let outcome = self
            .channels
            .supervise(async {
                let work = async {
                    let (admission, budget) = crate::transfers::content_admission(true)?;
                    permit = Some(admission.enter(&stop).await?);
                    let remote = self.channels.open(session, generation, &stop).await?;
                    let mut nonce = [0; 16];
                    rand::rngs::OsRng.try_fill_bytes(&mut nonce)?;
                    let nonce = nonce.iter().map(|b| format!("{b:02x}")).collect::<String>();
                    let observed = |path: &str, value: hspterm_ssh_core::transfer::FileProgress| {
                        *self.progress.lock() = Some(Progress {
                            generation,
                            local: local.to_owned(),
                            path: path.to_owned(),
                            done: value.acknowledged,
                            total: value.total,
                        });
                    };
                    Ok(match target {
                        None => {
                            hspterm_ssh_core::clipboard_image::upload_observed(
                                &remote, local, &nonce, &stop, &budget, observed,
                            )
                            .await?
                        }
                        Some((name, directory)) => {
                            hspterm_ssh_core::clipboard_image::upload_file_observed(
                                &remote,
                                hspterm_ssh_core::clipboard_image::FileUploadRequest {
                                    source: local,
                                    nonce: &nonce,
                                    name,
                                    directory,
                                },
                                &stop,
                                &budget,
                                observed,
                            )
                            .await?
                        }
                    })
                };
                tokio::pin!(work);
                tokio::select! {
                    result = &mut work => result,
                    _ = changed => {
                        stop.cancel();
                        // Do not drop an operation with outstanding WRITE requests.
                        work.await
                    }
                }
            })
            .await;
        self.active.lock().take();
        outcome
    }
    pub(crate) fn cancel(&self, generation: u64, local: &Path) -> bool {
        let active = self.active.lock();
        if let Some(work) = active
            .as_ref()
            .filter(|work| work.generation == generation && work.local == local)
        {
            work.stop.cancel();
            return true;
        }
        false
    }

    pub(crate) async fn stop(&self) -> Result<()> {
        if let Some(stop) = self.active.lock().as_ref() {
            stop.stop.cancel();
        }
        let _gate = self.gate.lock().await;
        self.channels.retire().await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancel_is_bound_to_both_generation_and_source_file() {
        let uploads = Uploads::default();
        let stop = CancellationToken::new();
        *uploads.active.lock() = Some(Active {
            generation: 7,
            local: PathBuf::from("one.png"),
            stop: stop.clone(),
        });
        assert!(!uploads.cancel(8, Path::new("one.png")));
        assert!(!uploads.cancel(7, Path::new("two.png")));
        assert!(!stop.is_cancelled());
        assert!(uploads.cancel(7, Path::new("one.png")));
        assert!(stop.is_cancelled());
        uploads.active.lock().take();
        assert!(!uploads.cancel(7, Path::new("one.png")));
    }
    #[test]
    fn snapshots_are_bound_to_generation_and_the_exact_local_upload() {
        let uploads = Uploads::default();
        *uploads.progress.lock() = Some(Progress {
            generation: 7,
            local: PathBuf::from("first.png"),
            path: "/tmp/private/clipboard.png".into(),
            done: 512,
            total: 1024,
        });
        assert_eq!(uploads.progress(8, Path::new("first.png")), "{}");
        assert_eq!(uploads.progress(7, Path::new("next.png")), "{}");
        let value: serde_json::Value =
            serde_json::from_str(&uploads.progress(7, Path::new("first.png"))).unwrap();
        assert_eq!(value["done"], 512);
        assert_eq!(value["path"], "/tmp/private/clipboard.png");
    }
}
