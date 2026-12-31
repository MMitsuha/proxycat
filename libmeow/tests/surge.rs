//! Cross-check the pinned kernel's module parser, rule parser and HTTPS
//! policy builder for both Apple platforms. The CA never enters a keychain.
use base64::{engine::general_purpose::STANDARD, Engine};
use meow_http::{Authority, PolicyBuilder};
use std::sync::Arc;

fn test_ca() -> Arc<Authority> {
    let temp = tempfile::tempdir().unwrap();
    let path = temp.path().join("identity.json");
    std::fs::write(&path, "{}").unwrap();
    meow_config::surge_modules::mitm_certificate(path.to_str().unwrap(), true).unwrap();
    let identity: serde_json::Value =
        serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let signing = &identity["mitm"];
    let archive = STANDARD
        .decode(signing["ca-p12"].as_str().unwrap())
        .unwrap();
    Arc::new(Authority::import(&archive, signing["ca-passphrase"].as_str().unwrap(), None).unwrap())
}

fn first_issue(text: &str, os: &str, ca: Arc<Authority>) -> &'static str {
    let Ok(module) = meow_module::parse(text, &Default::default(), os) else {
        return "parse";
    };
    if module.platform_mismatch {
        return "platform";
    }
    let rules: Vec<_> = module.rules.iter().map(|r| r.translated.clone()).collect();
    let mut builder = PolicyBuilder::default();
    if meow_config::rule_parser::parse_rules(&rules, &meow_rules::ParserContext::empty(), true)
        .is_err()
        || builder.extend(&module.https).is_err()
        || builder.build(ca).is_err()
    {
        return "policy";
    }
    if !module.ignored_sections.is_empty() {
        return "ignored";
    }
    if !module.scripts.is_empty() {
        return "script";
    }
    if rules.is_empty() && module.https.is_empty() {
        return "empty";
    }
    "ready"
}

#[test]
fn reject_partial_imports_on_both_platforms() {
    let ca = test_ca();
    for platform in ["ios", "macos"] {
        for (source, category) in [
            ("[URL Rewrite]\n^https://example.test/ - reject", "ignored"),
            ("[MITM]\nhostname = api.example.test\nskip-server-cert-verify = true", "policy"),
            ("[Rule]\nDOMAIN,news.example.test,REJECT\n[URL Rewrite]\n^https://example.test/ - reject", "ignored"),
            ("[Script]\ntask = type=cron, script-path=local.js", "script"),
            ("[MITM]\nhostname = %APPEND% api.example.test\n[Header Rewrite]\nhttp-request ^https://api header-add X-Preview on", "ready"),
            ("[Rule]\nDOMAIN,api.example.test,DIRECT", "ready"),
        ] {
            assert_eq!(first_issue(source, platform, ca.clone()), category, "{platform} {source}");
        }
    }
    let source = "#!system=iOS\n[Rule]\nDOMAIN,example.test,DIRECT";
    assert_eq!(first_issue(source, "macos", ca.clone()), "platform");
    assert_eq!(first_issue(source, "ios", ca), "ready");
}

#[test]
fn an_insert_or_replacement_can_expand_an_earlier_grant() {
    let ca = test_ca();
    let initial = "[MITM]\nhostname = -private.example.test,*.example.test";
    for (patch, matches) in [
        ("%APPEND% private.example.test", false),
        ("%INSERT% private.example.test", true),
        ("*.example.test", true),
    ] {
        let mut policy = PolicyBuilder::default();
        for source in [initial, &format!("[MITM]\nhostname = {patch}")] {
            let module = meow_module::parse(source, &Default::default(), "ios").unwrap();
            policy.extend(&module.https).unwrap();
        }
        let policy = policy.build(ca.clone()).unwrap().unwrap();
        assert_eq!(policy.matches("private.example.test", 443), matches);
        assert!(!policy.matches("private.example.test", 8443));
        assert!(!policy.matches("192.0.2.1", 443));
    }
}

#[test]
fn header_example_module_is_ready_on_both_platforms() {
    let ca = test_ca();
    let path =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../docs/examples/header.sgmodule");
    let source = std::fs::read_to_string(&path).expect("read docs/examples/header.sgmodule");
    for platform in ["ios", "macos"] {
        assert_eq!(
            first_issue(&source, platform, ca.clone()),
            "ready",
            "{platform}"
        );
        let module = meow_module::parse(&source, &Default::default(), platform).unwrap();
        assert!(!module.metadata.get("name").unwrap().is_empty());
        assert!(!module.metadata.get("desc").unwrap().is_empty());
        assert!(!module.https.is_empty());
        let mut builder = PolicyBuilder::default();
        builder.extend(&module.https).unwrap();
        let policy = builder.build(ca.clone()).unwrap().expect("HTTPS policy");
        assert!(policy.matches("probe.example.test", 443));
        assert!(!policy.matches("skip.example.test", 443));
        assert!(!policy.matches("probe.example.test", 8443));
    }
}
