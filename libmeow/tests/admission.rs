#[test]
fn legacy_off_still_requires_migration() {
    let old =
        "mitm: {enable: false, domain: [], ports: [80, 443], rules: []}\nrules: ['MATCH,DIRECT']";
    assert!(meow_config::parse_raw_yaml(old).is_err());
    let base = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
    assert!(base.mitm.is_none() && base.module.is_none() && base.script.is_none());
}

#[test]
fn direct_yaml_builds_without_modules() {
    let raw = meow_config::parse_raw_yaml("mode: rule\nrules: ['MATCH,DIRECT']").unwrap();
    let built = meow_config::rebuild_from_raw(&raw).unwrap();
    assert_eq!(built.rules.len(), 1);
    assert_eq!(built.rules[0].adapter(), "DIRECT");
    assert_eq!(
        built.proxies["DIRECT"].adapter_type(),
        meow_common::AdapterType::Direct
    );
}

#[test]
fn inline_proxies_keep_selector_order_and_rule_targets() {
    use meow_common::AdapterType;

    let raw = meow_config::parse_raw_yaml(
        r#"
strict: true
proxies:
  - {name: Tokyo, type: trojan, server: tokyo.example, port: 443, password: "00123"}
  - {name: Backup, type: ss, server: backup.example, port: 8443, cipher: aes-128-gcm, password: sample}
proxy-groups:
  - {name: Select, type: select, proxies: [Tokyo, Backup, DIRECT]}
rules:
  - DOMAIN-SUFFIX,example,Select
  - MATCH,DIRECT
"#,
    )
    .unwrap();
    assert_eq!(raw.proxies.as_ref().unwrap()[0]["password"], "00123");
    let built = meow_config::rebuild_from_raw(&raw).unwrap();
    assert_eq!(built.proxies["Tokyo"].adapter_type(), AdapterType::Trojan);
    assert_eq!(
        built.proxies["Backup"].adapter_type(),
        AdapterType::Shadowsocks
    );
    let group = &built.proxies["Select"];
    assert_eq!(group.adapter_type(), AdapterType::Selector);
    assert_eq!(group.members().unwrap(), ["Tokyo", "Backup", "DIRECT"]);
    assert_eq!(group.current().as_deref(), Some("Tokyo"));
    assert_eq!(built.rules.len(), 2);
    assert_eq!(built.rules[0].adapter(), "Select");
    assert_eq!(built.rules[1].adapter(), "DIRECT");
}

#[test]
fn strict_profiles_reject_unsupported_nodes_and_groups() {
    for (entry, name) in [
        ("proxies: [{name: BadNode, type: unknown}]", "BadNode"),
        (
            "proxy-groups: [{name: BadGroup, type: unknown, proxies: [DIRECT]}]",
            "BadGroup",
        ),
    ] {
        let yaml = format!("strict: true\n{entry}\nrules: ['MATCH,DIRECT']");
        let raw = meow_config::parse_raw_yaml(&yaml).unwrap();
        let Err(error) = meow_config::rebuild_from_raw(&raw) else {
            panic!("unexpectedly accepted {name}");
        };
        assert!(error.to_string().contains(name), "{error}");
    }
}

#[test]
fn strict_admission_rejects_unknown_rules_before_the_fallback() {
    let raw = meow_config::parse_raw_yaml(
        "strict: true\nrules: ['UNKNOWN-RULE,example.org,DIRECT', 'MATCH,DIRECT']",
    )
    .unwrap();
    let error = meow_config::validate_rule_admission_candidate(&raw, None).unwrap_err();
    assert!(error.to_string().contains("UNKNOWN-RULE"), "{error}");
    assert!(meow_config::rebuild_from_raw(&raw).is_err());
}
