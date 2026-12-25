use localsend::http::server::v2::PrepareUploadDecisionV2;
use localsend::model::{discovery::ProtocolType, transfer::FileDto};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use tokio::sync::oneshot;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ReceivePolicy {
    Auto,
    Trusted,
    Ask,
}

impl Default for ReceivePolicy {
    fn default() -> Self {
        Self::Auto
    }
}

#[derive(Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Config {
    pub root: String,
    pub alias: String,
    pub model: String,
    pub mobile: bool,
    pub port: u16,
    pub multicast: bool,
    #[serde(default)]
    pub receive_policy: ReceivePolicy,
}

#[derive(Clone, Deserialize)]
#[serde(tag = "action", rename_all = "camelCase")]
pub enum Command {
    Refresh,
    Probe {
        host: String,
        #[serde(default = "default_port")]
        port: u16,
        #[serde(default)]
        protocol: Option<String>,
    },
    Send {
        peer: String,
        #[serde(default)]
        id: Option<String>,
        #[serde(default)]
        text: Option<String>,
        #[serde(default)]
        paths: Option<Vec<String>>,
        #[serde(default)]
        pin: Option<String>,
    },
    Accept {
        id: String,
        #[serde(default)]
        remember: bool,
    },
    Decline {
        id: String,
    },
    Cancel {
        id: String,
    },
}

fn default_port() -> u16 {
    53317
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Identity {
    pub certificate: String,
    pub key: String,
    pub fingerprint: String,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Peer {
    pub id: String,
    pub alias: String,
    pub host: String,
    pub port: u16,
    pub protocol: String,
    pub mobile: bool,
    pub trusted: bool,
}

impl Peer {
    pub fn protocol(&self) -> ProtocolType {
        if self.protocol == "https" {
            ProtocolType::Https
        } else {
            ProtocolType::Http
        }
    }
}

pub struct Pending {
    pub peer: Peer,
    pub files: HashMap<String, FileDto>,
    pub decision: oneshot::Sender<PrepareUploadDecisionV2>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn config_defaults_receive_policy_to_auto() {
        let raw = r#"{"root":"/tmp","alias":"测试","model":"PC","mobile":false,"port":53317,"multicast":true}"#;
        let config: Config = serde_json::from_str(raw).expect("解析配置失败");
        assert_eq!(config.receive_policy, ReceivePolicy::Auto);
    }

    #[test]
    fn command_deserializes_all_variants() {
        let refresh: Command = serde_json::from_str(r#"{"action":"refresh"}"#).expect("refresh");
        assert!(matches!(refresh, Command::Refresh));

        let probe: Command = serde_json::from_str(r#"{"action":"probe","host":"192.168.1.2"}"#).expect("probe");
        match probe {
            Command::Probe { host, port, .. } => {
                assert_eq!(host, "192.168.1.2");
                assert_eq!(port, 53317);
            }
            _ => panic!("期望 probe"),
        }

        let cancel: Command = serde_json::from_str(r#"{"action":"cancel","id":"s1:f1"}"#).expect("cancel");
        assert!(matches!(cancel, Command::Cancel { id } if id == "s1:f1"));
    }
}
