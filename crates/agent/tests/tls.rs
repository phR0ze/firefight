//! Agent reaching the server through a TLS-terminating proxy (as behind Caddy) that only
//! accepts the post-quantum hybrid key exchange.

use std::sync::Arc;
use std::time::Duration;

use firefight_agent::config::AgentConfig;
use firefight_core::model::HostView;
use rcgen::{BasicConstraints, CertificateParams, CertifiedIssuer, IsCa, KeyPair, PKCS_ECDSA_P384_SHA384};
use rustls::crypto::aws_lc_rs::{self, kx_group};
use rustls::pki_types::{PrivateKeyDer, PrivatePkcs8KeyDer};
use tokio::net::TcpListener;
use tokio::sync::mpsc;
use tokio_rustls::TlsAcceptor;
use uuid::Uuid;

#[tokio::test]
async fn agent_connects_over_post_quantum_tls() {
    let dir = std::env::temp_dir().join(format!("firefight-tls-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();

    // A private CA the agent trusts through SSL_CERT_FILE, and a P-384 certificate for localhost.
    let mut ca_params = CertificateParams::new(Vec::<String>::new()).unwrap();
    ca_params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    let ca = CertifiedIssuer::self_signed(ca_params, KeyPair::generate_for(&PKCS_ECDSA_P384_SHA384).unwrap()).unwrap();
    let leaf_key = KeyPair::generate_for(&PKCS_ECDSA_P384_SHA384).unwrap();
    let leaf = CertificateParams::new(vec!["localhost".into()]).unwrap().signed_by(&leaf_key, &ca).unwrap();
    let ca_file = dir.join("ca.pem");
    std::fs::write(&ca_file, ca.pem()).unwrap();
    // SAFETY: this test binary runs this one test, before any thread reads the environment.
    unsafe { std::env::set_var("SSL_CERT_FILE", &ca_file) };

    let state = firefight_server::init_with(&dir.join("server"), &firefight_server::Options::default()).unwrap();
    let token = state.admin_token.to_string();
    let backend = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let backend_addr = backend.local_addr().unwrap();
    tokio::spawn(firefight_server::serve(backend, state));

    // The proxy: TLS 1.3 with X25519MLKEM768 only, so a classical-only client can't connect.
    let provider =
        rustls::crypto::CryptoProvider { kx_groups: vec![kx_group::X25519MLKEM768], ..aws_lc_rs::default_provider() };
    let tls = rustls::ServerConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(
            vec![leaf.der().clone()],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(leaf_key.serialize_der())),
        )
        .unwrap();
    let acceptor = TlsAcceptor::from(Arc::new(tls));
    let proxy = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy_port = proxy.local_addr().unwrap().port();
    let (groups_tx, mut groups) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        loop {
            let (stream, _) = proxy.accept().await.unwrap();
            let (acceptor, groups_tx) = (acceptor.clone(), groups_tx.clone());
            tokio::spawn(async move {
                let Ok(mut tls) = acceptor.accept(stream).await else { return };
                let _ = groups_tx.send(tls.get_ref().1.negotiated_key_exchange_group().map(|g| g.name()));
                let mut upstream = tokio::net::TcpStream::connect(backend_addr).await.unwrap();
                let _ = tokio::io::copy_bidirectional(&mut tls, &mut upstream).await;
            });
        }
    });

    let cfg = AgentConfig {
        server: format!("https://localhost:{proxy_port}"),
        name: "tls-agent".into(),
        ui_port: 0,
        host_id: None,
        token: None,
        enroll_key: None,
    };
    let ui = TcpListener::bind("127.0.0.1:0").await.unwrap();
    tokio::spawn(firefight_agent::run(cfg, Some(dir.join("agent.toml")), ui));

    let group = tokio::time::timeout(Duration::from_secs(10), groups.recv()).await.expect("agent never connected");
    assert_eq!(group.flatten(), Some(rustls::NamedGroup::X25519MLKEM768));

    let http = reqwest::Client::new();
    let mut online = false;
    for _ in 0..100 {
        let hosts: Vec<HostView> = http
            .get(format!("http://{backend_addr}/api/admin/hosts"))
            .bearer_auth(&token)
            .send()
            .await
            .unwrap()
            .json()
            .await
            .unwrap();
        if hosts.iter().any(|h| h.online && h.name == "tls-agent") {
            online = true;
            break;
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(online, "agent never showed up through the TLS proxy");
    let _ = std::fs::remove_dir_all(&dir);
}
