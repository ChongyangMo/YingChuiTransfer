use crate::{
    emit,
    engine::Engine,
    fail, lock_mutex, storage,
    types::{Peer, Pending, ReceivePolicy},
};
use anyhow::{ensure, Context};
use localsend::{
    http::server::{
        common::save::FileUploadTarget,
        v2::{PrepareUploadDecisionV2, ServerEventV2},
    },
    model::discovery::DeviceType,
};
use serde_json::json;
use std::{collections::HashSet, sync::Arc};
use tokio::sync::{mpsc, oneshot};

pub async fn handle(engine: Arc<Engine>, event: ServerEventV2) {
    match event {
        ServerEventV2::Register { ip, info } => {
            if let Err(err) = engine
                .upsert(Peer {
                    id: info.fingerprint,
                    alias: info.alias,
                    host: ip.to_string(),
                    port: info.port,
                    protocol: info.protocol.as_str().into(),
                    mobile: info.device_type == Some(DeviceType::Mobile),
                    trusted: false,
                })
                .await
            {
                fail("记录设备失败", err);
            }
        }
        ServerEventV2::PrepareUpload {
            session_id,
            ip,
            info,
            cert_fingerprint,
            files,
            decision_tx,
        } => {
            let peer_id = cert_fingerprint.unwrap_or(info.fingerprint);
            let is_trusted = lock_mutex(&engine.trusted).contains(&peer_id);
            let peer = Peer {
                id: peer_id,
                alias: info.alias,
                host: ip.to_string(),
                port: info.port,
                protocol: info.protocol.as_str().into(),
                mobile: info.device_type == Some(DeviceType::Mobile),
                trusted: is_trusted,
            };
            let names: HashSet<_> = files
                .values()
                .map(|file| file.file_name.to_lowercase())
                .collect();
            let root = engine.root.clone();
            let sid_for_check = session_id.clone();
            let valid_files = !files.is_empty()
                && files.len() <= 1000
                && names.len() == files.len()
                && files.values().all(|file| {
                    file.size <= 1024 * 1024 * 1024 * 1024
                        && storage::receive_path(&root, &sid_for_check, &file.file_name).is_ok()
                });
            if !valid_files {
                let _ = decision_tx.send(PrepareUploadDecisionV2::Decline);
                fail("拒绝接收", "文件名或数量无效");
                return;
            }

            let count = files.len();
            let total_size: u64 = files.values().map(|f| f.size).sum();
            let preview_text = single_text_preview(&files);
            let peer_alias = peer.alias.clone();
            let peer_fingerprint = peer.id.clone();

            lock_mutex(&engine.pending).insert(
                session_id.clone(),
                Pending {
                    peer,
                    files,
                    decision: decision_tx,
                },
            );

            let auto_accept = match engine.config.receive_policy {
                ReceivePolicy::Auto => true,
                ReceivePolicy::Trusted => is_trusted,
                ReceivePolicy::Ask => false,
            };

            if auto_accept {
                if let Err(err) = decide(&engine, &session_id, true, false).await {
                    fail("接收失败", err);
                }
            } else {
                emit(json!({
                    "type": "incoming",
                    "id": session_id,
                    "peer": peer_fingerprint,
                    "alias": peer_alias,
                    "count": count,
                    "size": total_size,
                    "text": preview_text
                }));
            }
        }
        ServerEventV2::FileUpload {
            session_id,
            file_id,
            file,
            target_tx,
        } => {
            let path = match storage::receive_path(&engine.root, &session_id, &file.file_name) {
                Ok(path) => path,
                Err(err) => {
                    fail("接收失败", err);
                    return;
                }
            };
            let part = path.with_file_name(format!("{}.part", uuid::Uuid::new_v4()));
            let (result_tx, result_rx) = oneshot::channel();
            let (progress_tx, mut progress_rx) = mpsc::channel(1);
            let id = format!("{session_id}:{file_id}");
            emit(json!({
                "type": "transfer",
                "id": id,
                "session": session_id,
                "name": file.file_name,
                "size": file.size,
                "direction": "receive"
            }));
            let _ = target_tx.send(FileUploadTarget::Path {
                path: part.clone(),
                result_tx,
                progress_tx: Some(progress_tx),
            });
            let progress_id = id.clone();
            tokio::spawn(async move {
                while let Some(bytes) = progress_rx.recv().await {
                    emit(json!({"type": "progress", "id": progress_id, "bytes": bytes}));
                }
            });
            tokio::spawn(async move {
                let outcome = async {
                    result_rx
                        .await
                        .context("发送端已断开")?
                        .map_err(anyhow::Error::msg)?;
                    let is_cancelled = {
                        let cancelled = lock_mutex(&engine.cancelled);
                        cancelled.contains(&session_id) || cancelled.contains(&id)
                    };
                    ensure!(!is_cancelled, "接收已取消");
                    tokio::fs::rename(&part, &path).await?;
                    Ok::<_, anyhow::Error>(())
                }
                .await;
                match outcome {
                    Ok(()) => emit(json!({
                        "type": "received",
                        "id": id,
                        "name": file.file_name,
                        "path": path,
                        "size": file.size,
                        "fileType": file.file_type
                    })),
                    Err(err) => {
                        if part.exists() {
                            if let Err(cleanup) = tokio::fs::remove_file(&part).await {
                                fail("清理未完成文件失败", cleanup);
                            }
                        }
                        emit(json!({
                            "type": "failed",
                            "id": id,
                            "message": format!("接收失败：{err}")
                        }));
                    }
                }
            });
        }
        ServerEventV2::PrepareUploadAborted { session_id } => {
            lock_mutex(&engine.pending).remove(&session_id);
            cleanup_cancelled(&engine, &session_id);
            emit(json!({"type": "dismiss", "id": session_id}));
        }
        ServerEventV2::SessionEnd { session_id, reason } => {
            cleanup_cancelled(&engine, &session_id);
            emit(json!({"type": "sessionEnd", "id": session_id, "reason": format!("{reason:?}")}));
        }
        ServerEventV2::ListenerFailed { error } => fail("接收服务已停止，请重新连接", error),
        ServerEventV2::CancelReceived { ip, session_id } => {
            emit(json!({"type": "remoteCancel", "id": session_id, "host": ip.to_string()}));
        }
    }
}

fn cleanup_cancelled(engine: &Engine, session_id: &str) {
    let prefix = format!("{session_id}:");
    let mut cancelled = lock_mutex(&engine.cancelled);
    cancelled.retain(|entry| entry != session_id && !entry.starts_with(&prefix));
}

fn single_text_preview(
    files: &std::collections::HashMap<String, localsend::model::transfer::FileDto>,
) -> Option<String> {
    if files.len() != 1 {
        return None;
    }
    files
        .values()
        .next()
        .filter(|f| f.file_type == "text/plain" && f.size <= 100_000)
        .and_then(|f| f.preview.as_ref().filter(|p| p.len() as u64 == f.size))
        .cloned()
}

pub async fn decide(
    engine: &Engine,
    id: &str,
    accept: bool,
    remember: bool,
) -> anyhow::Result<()> {
    let pending = lock_mutex(&engine.pending)
        .remove(id)
        .context("发送请求已失效")?;
    if !accept {
        pending
            .decision
            .send(PrepareUploadDecisionV2::Decline)
            .map_err(|_| anyhow::anyhow!("发送端已断开"))?;
        emit(json!({"type": "dismiss", "id": id}));
        return Ok(());
    }
    if remember {
        ensure!(pending.peer.protocol == "https", "只能记住使用加密连接的设备");
        let peer_id = pending.peer.id.clone();
        let snapshot = {
            let mut trusted = lock_mutex(&engine.trusted);
            trusted.insert(peer_id.clone());
            trusted.clone()
        };
        let path = engine.root.join("trusted.json");
        tokio::task::spawn_blocking(move || storage::save(&path, &snapshot)).await??;
        engine.update_peer_trust(&peer_id);
    }
    let text = single_text_preview(&pending.files);
    let ids = if text.is_some() {
        HashSet::new()
    } else {
        pending.files.keys().cloned().collect()
    };
    pending
        .decision
        .send(PrepareUploadDecisionV2::Accept(ids))
        .map_err(|_| anyhow::anyhow!("发送端已断开"))?;
    if let Some(text) = text {
        emit(json!({"type": "text", "id": id, "alias": pending.peer.alias, "text": text}));
    }
    emit(json!({"type": "dismiss", "id": id}));
    Ok(())
}
