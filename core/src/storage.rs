use crate::types::Identity;
use anyhow::{ensure, Context};
use serde::{de::DeserializeOwned, Serialize};
use std::{
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

pub fn save<T: Serialize>(path: &Path, value: &T) -> anyhow::Result<()> {
    let bytes = serde_json::to_vec_pretty(value)?;
    save_bytes(path, &bytes)
}

pub fn save_bytes(path: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    // 数据目录可能在运行期间被外部删除，写入前补建，避免 os error 3。
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("创建目录失败：{}", parent.display()))?;
    }
    // 使用随机临时文件名，避免 iOS 主应用与分享扩展并发保存时互相覆盖。
    let stem = path
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("data");
    let temp = path.with_file_name(format!(".{stem}.{}.tmp", Uuid::new_v4().simple()));
    if let Err(error) = write_and_rename(&temp, path, bytes) {
        let _ = fs::remove_file(&temp);
        return Err(error);
    }
    Ok(())
}

fn write_and_rename(temp: &Path, path: &Path, bytes: &[u8]) -> anyhow::Result<()> {
    fs::write(temp, bytes).with_context(|| format!("写入失败：{}", temp.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(temp, fs::Permissions::from_mode(0o600))?;
    }
    fs::rename(temp, path).with_context(|| format!("替换文件失败：{}", path.display()))?;
    Ok(())
}

pub fn load<T: DeserializeOwned>(path: &Path) -> anyhow::Result<T> {
    let content = fs::read(path).with_context(|| format!("读取配置失败：{}", path.display()))?;
    Ok(serde_json::from_slice(&content)?)
}

pub fn identity(root: &Path) -> anyhow::Result<Identity> {
    fs::create_dir_all(root)?;
    let path = root.join("identity.json");
    if path.exists() {
        return load(&path);
    }
    let cert = localsend::crypto::cert::generate_self_signed()?;
    let identity = Identity {
        certificate: cert.certificate_pem,
        key: cert.private_key_pem,
        fingerprint: cert.fingerprint,
    };
    save(&path, &identity)?;
    Ok(identity)
}

pub fn receive_path(root: &Path, session: &str, name: &str) -> anyhow::Result<PathBuf> {
    ensure!(
        !session.is_empty()
            && !session.contains('/')
            && !session.contains('\\')
            && session != "."
            && session != "..",
        "会话编号无效"
    );
    ensure!(
        !name.is_empty() && name.len() <= 240 && !name.chars().any(|c| c.is_control()),
        "文件名无效"
    );
    ensure!(
        !name.contains('/') && !name.contains('\\') && name != "." && name != "..",
        "不支持目录或不安全的文件名"
    );
    let dir = root.join("received").join(session);
    fs::create_dir_all(&dir)?;
    let path = dir.join(name);
    ensure!(!path.exists(), "同名文件已经存在");
    Ok(path)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn receive_path_rejects_traversal_and_control_chars() {
        let root = std::env::temp_dir().join(format!("qt_test_{}", Uuid::new_v4().simple()));
        assert!(receive_path(&root, "s1", "../evil.txt").is_err());
        assert!(receive_path(&root, "s1", "a/b.txt").is_err());
        assert!(receive_path(&root, "s1", "a\\b.txt").is_err());
        assert!(receive_path(&root, "../s1", "ok.txt").is_err());
        assert!(receive_path(&root, "s1", "bad\0name.txt").is_err());
        let ok = receive_path(&root, "s1", "photo.jpg").expect("合法路径应通过");
        assert!(ok.ends_with(Path::new("received").join("s1").join("photo.jpg")));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn save_and_load_roundtrip_uses_unique_temp_file() {
        let root = std::env::temp_dir().join(format!("qt_test_{}", Uuid::new_v4().simple()));
        let target = root.join("sample.json");
        let payload = serde_json::json!({"alias": "测试机", "port": 53317});
        save(&target, &payload).expect("保存失败");
        let loaded: serde_json::Value = load(&target).expect("读取失败");
        assert_eq!(loaded, payload);
        let _ = fs::remove_dir_all(&root);
    }
}
