use super::{doctor::doctor, simulate::simulate, syntax::location};
use anyhow::Result;
use serde_json::{json, Value};
use std::path::Path;

#[test]
fn base_templates_pass_offline_validation_and_exclude_mitm() {
    for yaml in [
        include_str!("../../../BundledAssets/default-profile.yaml"),
        include_str!("../../../sample-profile.yaml"),
    ] {
        let (raw, plan) = crate::profile::parse(yaml, &Default::default(), false).unwrap();
        assert!(raw.mitm.is_none() && plan.install_dns);
        assert_eq!(raw.rules.as_ref().unwrap().len(), 2);
        let root = tempfile::tempdir().unwrap();
        crate::profile::validate(raw, root.path()).unwrap();
    }
}

#[test]
fn rule_batches_honor_metadata_and_address_overrides() {
    let root = tempfile::tempdir().unwrap();
    let yaml = "rules:\n  - IN-TYPE,SOCKS5,DIRECT\n  - AND,((PROCESS-NAME,Browser),(SRC-IP-CIDR,192.0.2.0/24)),REJECT\n  - MATCH,DIRECT";
    let args = json!({"batch":{"cases":[{"destination":"example.org","network":"TCP","metadata":{"processPath":"/tmp/Browser","sourceIP":"192.0.2.1","inboundType":"TUN"}}],"trace":true}});
    let result = simulate(yaml, &args, root.path()).unwrap();
    assert_eq!(result[0]["policy"], "REJECT");
    assert_eq!(result[0]["trace"][0]["reason"], "contextMismatch");
    assert_eq!(result[0]["match"]["line"], 3);
}

#[test]
fn rule_location_preserves_source_and_inline_comments() {
    let yaml = "# 🐈\r\nrules:\r\n  - MATCH,DIRECT # DIRECT\r\n";
    let args = json!({"position":1,"line":3,"text":"MATCH,DIRECT","target":"REJECT"});
    assert_eq!(
        location(yaml, &args).unwrap(),
        yaml.replacen("MATCH,DIRECT", "MATCH,REJECT", 1)
    );
    assert!(location(&format!("\n{yaml}"), &args).is_err());
}

#[test]
fn same_kernel_uses_surge_prefix_and_reports_dns_need() {
    let yaml = "rules:\n  - IP-CIDR,192.0.2.0/24,REJECT\n  - MATCH,DIRECT";
    let root = tempfile::tempdir().unwrap();
    let module = json!([{"id":"2134b7db-6635-4e60-8f57-328368f49740","source":"[Rule]\nDOMAIN,api.test,REJECT","allowPolicy":true,"enabled":true}]);
    let args = json!({"batch":{"cases":[{"destination":"api.test","network":"TCP"},{"destination":"other.test","network":"TCP"}],"trace":true},"modules":module.to_string()});
    let result = simulate(yaml, &args, root.path()).unwrap();
    assert_eq!(result[0]["match"]["module"], true);
    assert_eq!(result[1]["issues"][0]["reason"], "dns");
    assert_eq!(result[1]["match"]["line"], 3);
}

#[test]
fn targets_follow_the_kernel_grammar() -> Result<()> {
    for (line, target, expected) in [
        ("DOMAIN,example.org,src", "src", "DOMAIN,example.org,REJECT"),
        ("MATCH,no-drop", "no-drop", "MATCH,REJECT"),
        (
            "IP-CIDR,192.0.2.0/24, no-resolve ,src,no-resolve",
            "no-resolve",
            "IP-CIDR,192.0.2.0/24, REJECT ,src,no-resolve",
        ),
        (
            "DOMAIN-REGEX,^a{1,2}$,src",
            "src",
            "DOMAIN-REGEX,^a{1,2}$,REJECT",
        ),
        (
            "PROCESS-PATH-REGEX,a,b,no-resolve",
            "no-resolve",
            "PROCESS-PATH-REGEX,a,b,REJECT",
        ),
        (
            "AND,((NETWORK,tcp),(DOMAIN,x)),src",
            "src",
            "AND,((NETWORK,tcp),(DOMAIN,x)),REJECT",
        ),
        (
            "SUB-RULE,(NETWORK,tcp),inner,src",
            "src",
            "SUB-RULE,(NETWORK,tcp),inner,REJECT",
        ),
        (
            "RULE-SET,src,no-drop,src",
            "no-drop",
            "RULE-SET,src,REJECT,src",
        ),
    ] {
        let yaml = format!("rules: ['{line}'] # keep\nproxy-providers: {{}}\nrule-providers: {{src: {{type: inline, behavior: domain, payload: [example.org]}}}}\nsub-rules: {{inner: ['MATCH,DIRECT']}}");
        let mut args = json!({"position":1,"line":1,"text":line});
        assert_eq!(location(&yaml, &args)?["policy"], target, "{line}");
        args["target"] = json!("REJECT");
        assert_eq!(location(&yaml, &args)?, yaml.replacen(line, expected, 1));
    }
    Ok(())
}

#[test]
fn doctor_distinguishes_block_names_fallbacks_and_quoted_setting_keys() -> Result<()> {
    let src = r#"{"log-level": debug, 'secret': value, external-controller-cors: {allow-origins: ['*']}, dns: {enhanced-mode: fake-ip},
        rules: ['SUB-RULE,(NETWORK,tcp),outer,Unknown'],
        sub-rules: {outer: ['SUB-RULE,(DOMAIN,x),nested,DIRECT'], nested: []}}"#;
    let findings = doctor(src, &json!({}))?;
    let findings = findings.as_array().unwrap();
    assert_eq!(findings.len(), 5, "{findings:?}");
    for subject in [
        "log-level",
        "secret",
        "external-controller-cors",
        "dns.enhanced-mode",
    ] {
        assert!(findings
            .iter()
            .any(|v| v["subject"] == subject && v["line"] == 1));
    }
    assert!(findings
        .iter()
        .any(|v| v["code"] == "missingTarget" && v["subject"] == "Unknown" && v["line"] == 2));
    assert!(
        doctor("rules: ['SUB-RULE,(NETWORK,tcp),lost,DIRECT']", &json!({}))?
            .as_array()
            .unwrap()
            .iter()
            .any(|v| v["code"] == "missingSubRule" && v["subject"] == "lost")
    );
    Ok(())
}

fn batch(host: &str) -> Value {
    json!({"batch":{"cases":[{"destination":host,"network":"TCP"}],"trace":true}})
}

#[test]
fn unresolved_plain_subrule_cannot_win_through_its_trace() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let yaml = "rules: ['SUB-RULE,block', 'MATCH,DIRECT']\nsub-rules:\n  block: ['DOMAIN,example.org,REJECT', 'IP-CIDR,192.0.2.0/24,REJECT']";
    let result = simulate(yaml, &batch("example.org"), tmp.path())?;
    assert_eq!(result[0]["policy"], "DIRECT");
    assert_eq!(result[0]["match"]["position"], 2);
    assert_eq!(result[0]["issues"][0]["reason"], "dns");
    assert_eq!(result[0]["trace"].as_array().unwrap().len(), 2);
    let mut resolved = batch("example.org");
    resolved["batch"]["resolvedIPs"] = json!(["192.0.2.4"]);
    let result = simulate(yaml, &resolved, tmp.path())?;
    assert_eq!(result[0]["match"]["scope"], "block");
    assert_eq!(result[0]["policy"], "REJECT");
    Ok(())
}

#[test]
fn conditional_exhaustion_pass_rule_and_pass_use_kernel_verdicts() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let yaml = "proxy-groups: [{name: selectPass, type: select, proxies: [PASS-RULE]}]\nrules: ['SUB-RULE,(NETWORK,tcp),block,REJECT','MATCH,DIRECT']\nsub-rules:\n  block: ['MATCH,selectPass','MATCH,PASS-RULE']";
    let result = simulate(yaml, &batch("example.org"), tmp.path())?;
    assert_eq!(result[0]["policy"], "REJECT");
    assert_eq!(result[0]["match"]["scope"], "");
    assert_eq!(result[0]["match"]["position"], 1);
    let nested = simulate(
        &yaml.replace("MATCH,PASS-RULE", "MATCH,DIRECT"),
        &batch("example.org"),
        tmp.path(),
    )?;
    assert_eq!(nested[0]["policy"], "DIRECT");
    assert_eq!(nested[0]["match"]["scope"], "block");
    assert_eq!(nested[0]["match"]["position"], 2);
    let pass = simulate(
        &yaml.replace("MATCH,PASS-RULE", "MATCH,PASS"),
        &batch("example.org"),
        tmp.path(),
    )?;
    assert_eq!(pass[0]["policy"], "DIRECT");
    assert_eq!(pass[0]["match"]["position"], 2);
    let root_pass = simulate(
        "rules: ['MATCH,PASS-RULE','MATCH,DIRECT']",
        &batch("example.org"),
        tmp.path(),
    )?;
    assert_eq!(root_pass[0]["policy"], "PASS-RULE");
    Ok(())
}

#[test]
fn simulation_uses_the_installed_provider_not_just_its_registration() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let work = dir.path().join("Working");
    std::fs::create_dir_all(work.join("rules"))?;
    let cache = work.join("rules/sites.yaml");
    for vehicle in ["http", "file"] {
        let yaml = format!("rule-providers:\n  sites: {{type: {vehicle}, behavior: domain, format: yaml, path: rules/sites.yaml, url: 'https://example.invalid/sites'}}\nrules:\n  - DOMAIN,early.example,DIRECT\n  - RULE-SET,sites,REJECT\n  - MATCH,DIRECT");
        for data in [
            None,
            Some("payload: ["),
            Some("payload: []"),
            Some("payload: [example.org]"),
        ] {
            if let Some(data) = data {
                std::fs::write(&cache, data)?;
            } else {
                let _ = std::fs::remove_file(&cache);
            }
            let result = simulate(&yaml, &batch("example.org"), dir.path())?;
            let row = &result[0];
            if data == Some("payload: [example.org]") {
                assert_eq!(row["policy"], "REJECT");
                assert_eq!(row["issues"], json!([]));
                let miss = simulate(&yaml, &batch("absent.example"), dir.path())?;
                assert_eq!(miss[0]["trace"][1]["reason"], "outsideSet");
                assert_eq!(miss[0]["issues"], json!([]));
            } else {
                assert_eq!(row["policy"], "DIRECT");
                assert_eq!(
                    row["issues"][0]["reason"], "provider",
                    "{vehicle} {data:?} {row}"
                );
                assert_eq!(row["issues"][0]["rule"]["line"], 5);
                let early = simulate(&yaml, &batch("early.example"), dir.path())?;
                assert_eq!(early[0]["issues"], json!([]));
            }
        }
    }
    Ok(())
}

#[test]
fn missing_and_corrupt_geo_resources_are_unverified() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let work = dir.path().join("Working");
    std::fs::create_dir_all(&work)?;
    for (key, rule) in [
        ("mmdb", "GEOIP,US"),
        ("asn", "IP-ASN,12345"),
        ("geosite", "GEOSITE,test"),
    ] {
        let yaml =
            format!("geodata: {{{key}-path: test-{key}}}\nrules: ['{rule},REJECT','MATCH,DIRECT']");
        for corrupt in [false, true] {
            if corrupt {
                std::fs::write(work.join(format!("test-{key}")), b"bad data")?;
            }
            let result = simulate(&yaml, &batch("192.0.2.2"), dir.path())?;
            assert_eq!(result[0]["issues"][0]["reason"], "geo", "{key} {result}");
            assert_eq!(result[0]["issues"][0]["rule"]["line"], 2);
        }
    }
    // One V2Ray GeoSite entry for category test and exact domain example.org.
    std::fs::write(
        work.join("test-geosite"),
        b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
    )?;
    let yaml =
        "geodata: {geosite-path: test-geosite}\nrules: ['GEOSITE,test,REJECT','MATCH,DIRECT']";
    let hit = simulate(yaml, &batch("example.org"), dir.path())?;
    assert_eq!(hit[0]["policy"], "REJECT");
    assert_eq!(hit[0]["issues"], json!([]));
    let miss = simulate(yaml, &batch("other.example"), dir.path())?;
    assert_eq!(miss[0]["issues"], json!([]));
    Ok(())
}

#[test]
fn nested_conditions_propagate_missing_resources_only_when_reached() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let yaml = "geodata: {mmdb-path: missing.mmdb}\nrules: ['SUB-RULE,(NETWORK,tcp),nested,DIRECT','MATCH,REJECT']\nsub-rules:\n  nested: ['NOT,((GEOIP,US)),REJECT']";
    let hit = simulate(yaml, &batch("192.0.2.2"), tmp.path())?;
    assert_eq!(hit[0]["issues"][0]["reason"], "geo");
    assert_eq!(hit[0]["issues"][0]["rule"]["scope"], "nested");
    let miss = simulate(
        &yaml.replace("NETWORK,tcp", "NETWORK,udp"),
        &batch("192.0.2.2"),
        tmp.path(),
    )?;
    assert_eq!(miss[0]["issues"], json!([]));
    assert_eq!(miss[0]["match"]["position"], 2);
    let gate = "geodata: {mmdb-path: missing.mmdb}\nrules: ['SUB-RULE,(!(GEOIP,US)),nested,DIRECT']\nsub-rules:\n  nested: ['MATCH,REJECT']";
    let gated = simulate(gate, &batch("192.0.2.2"), tmp.path())?;
    assert_eq!(gated[0]["issues"][0]["rule"]["scope"], "");
    assert_eq!(gated[0]["issues"][0]["reason"], "geo");
    let invalid = "rule-providers: {sites: {type: file, behavior: domain, path: data, format: bogus}}\nrules: ['RULE-SET,sites,DIRECT']";
    assert!(simulate(invalid, &batch("example.org"), tmp.path()).is_err());
    Ok(())
}

#[test]
fn bundled_country_and_asn_indexes_resolve_when_installed() -> Result<()> {
    // The Geo bundle is generated and absent in a source-only checkout.
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("../BundledAssets/geo");
    if !source.join("country.mmdb").is_file() || !source.join("ASN.mmdb").is_file() {
        return Ok(());
    }
    let dir = tempfile::tempdir()?;
    let work = dir.path().join("Working");
    std::fs::create_dir_all(&work)?;
    for file in ["country.mmdb", "ASN.mmdb"] {
        std::fs::copy(source.join(file), work.join(file))?;
    }
    // The two databases are updated independently. Use their direct
    // lookups as the oracle instead of hard-coding an anycast location.
    use maxminddb::{PathElement::Key, Reader};
    let country = Reader::from_source(std::fs::read(work.join("country.mmdb"))?)?;
    let asns = Reader::from_source(std::fs::read(work.join("ASN.mmdb"))?)?;
    let mut verified = false;
    for ip in ["8.8.8.8", "1.1.1.1", "9.9.9.9", "223.5.5.5"] {
        let country = country
            .lookup(ip.parse()?)?
            .decode_path::<&str>(&[Key("country"), Key("iso_code")])?;
        let asn = asns
            .lookup(ip.parse()?)?
            .decode_path::<u32>(&[Key("autonomous_system_number")])?;
        let (Some(country), Some(asn)) = (country, asn) else {
            continue;
        };
        let yaml = format!("geodata: {{mmdb-path: country.mmdb, asn-path: ASN.mmdb}}\nrules: ['AND,((GEOIP,{country}),(IP-ASN,{asn})),REJECT', 'MATCH,DIRECT']");
        let result = simulate(&yaml, &batch(ip), dir.path())?;
        assert_eq!(result[0]["issues"], json!([]));
        assert_eq!(
            result[0]["policy"], "REJECT",
            "{ip} {country} {asn}: {result}"
        );
        let classical = format!(
            r#"geodata: {{mmdb-path: country.mmdb, asn-path: ASN.mmdb}}
rule-providers:
  locations: {{type: inline, behavior: classical, payload: ['AND,((GEOIP,{country}),(IP-ASN,{asn}))']}}
rules: ['RULE-SET,locations,REJECT','MATCH,DIRECT']"#
        );
        let provider = simulate(&classical, &batch(ip), dir.path())?;
        assert_eq!(provider[0]["issues"], json!([]));
        assert_eq!(provider[0]["policy"], "REJECT");
        verified = true;
        break;
    }
    assert!(
        verified,
        "No shared sample address in GeoIP and ASN databases"
    );
    Ok(())
}

#[test]
fn classical_geo_predicates_require_their_own_loaded_category() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let work = temp.path().join("Working");
    std::fs::create_dir_all(work.join("rule-providers"))?;
    let db = work.join("categories.dat");
    let cache = work.join("rule-providers/sites.yaml");
    let valid = b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org";
    for (vehicle, payload) in [
        ("type: inline, payload: ['GEOSITE,test']", ""),
        (
            "type: file, path: rule-providers/sites.yaml",
            "payload: ['GEOSITE,test']",
        ),
        (
            "type: http, url: 'https://example.invalid/sites'",
            "payload: ['GEOSITE,test']",
        ),
        (
            "type: http, format: text, url: 'https://example.invalid/sites'",
            "# rules\nAND,((NETWORK,tcp),(GEOSITE,test))\n",
        ),
        (
            "type: inline, payload: ['and,((NETWORK,tcp),(GEOSITE,test))']",
            "",
        ),
        (
            "type: file, path: rule-providers/sites.yaml",
            "payload: ['oR,((NETWORK,udp),(GeoSite,test))']",
        ),
        (
            "type: http, url: 'https://example.invalid/sites'",
            "payload: ['NoT,((not,((GEOSITE,test))))']",
        ),
        (
            "type: http, format: text, url: 'https://example.invalid/sites'",
            "aNd,((NETWORK,tcp),(Or,((NETWORK,udp),(GeoSite,test))))\n",
        ),
    ] {
        let yaml = format!("geodata: {{geosite-path: categories.dat}}\nrule-providers:\n  sites: {{behavior: classical, {vehicle}}}\nrules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']");
        if !payload.is_empty() {
            std::fs::write(&cache, payload)?;
        }
        for contents in [None, Some(&b"bad data"[..]), Some(&valid[..])] {
            if let Some(data) = contents {
                std::fs::write(&db, data)?;
            } else if db.exists() {
                std::fs::remove_file(&db)?;
            }
            let hit = simulate(&yaml, &batch("example.org"), temp.path())?;
            let miss = simulate(&yaml, &batch("other.example"), temp.path())?;
            if contents == Some(&valid[..]) {
                assert_eq!(hit[0]["policy"], "REJECT", "{vehicle}: {hit}");
                assert_eq!(hit[0]["issues"], json!([]));
                assert_eq!(miss[0]["policy"], "DIRECT");
                assert_eq!(miss[0]["issues"], json!([]));
            } else {
                for result in [hit, miss] {
                    assert_eq!(result[0]["policy"], "DIRECT");
                    assert_eq!(
                        result[0]["issues"][0]["reason"], "geo",
                        "{vehicle}: {result}"
                    );
                    assert_eq!(result[0]["issues"][0]["rule"]["position"], 1);
                }
            }
            let raw = crate::profile::parse(&yaml, &Default::default(), false)?.0;
            let cfg = crate::offline(|| {
                crate::runtime().block_on(meow_config::build_config(raw.clone(), Some(&work)))
            })?;
            let rebuilt = crate::offline(|| {
                meow_config::rebuild_from_raw_with_cache_dir(&raw, Some(&work), None)
            })?;
            assert_eq!(cfg.rule_providers["sites"].rule_count(), 1);
            let ready = contents == Some(&valid[..]);
            assert_eq!(
                crate::profile::targets(
                    &cfg.proxies,
                    &cfg.rules,
                    &cfg.sub_rules,
                    &crate::profile::ProviderChecks::startup(&cfg, &work, &Default::default())
                )
                .is_ok(),
                ready,
                "startup {vehicle}"
            );
            assert_eq!(
                crate::profile::targets(
                    &rebuilt.proxies,
                    &rebuilt.rules,
                    &rebuilt.sub_rules,
                    &crate::profile::ProviderChecks::rebuilt(&raw, &rebuilt, &work)
                )
                .is_ok(),
                ready,
                "reload {vehicle}"
            );
        }
    }
    Ok(())
}

#[test]
fn classical_issues_follow_only_reached_providers_and_do_not_scan_regex_text() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let source = r#"geodata: {geosite-path: absent.dat}
rule-providers:
  literal: {type: inline, behavior: classical, payload: ['DOMAIN-REGEX,^(GEOSITE,test|example[.]org)$']}
  geo: {type: inline, behavior: classical, payload: ['GEOSITE,test']}
rules:
  - RULE-SET,literal,DIRECT
  - SUB-RULE,(NETWORK,tcp),nested,DIRECT
sub-rules:
  nested: ['AND,((NETWORK,tcp),(RULE-SET,geo)),REJECT']
"#;
    let early = simulate(source, &batch("example.org"), temp.path())?;
    assert_eq!(early[0]["match"]["position"], 1);
    assert_eq!(early[0]["issues"], json!([]));
    let late = simulate(source, &batch("other.example"), temp.path())?;
    assert_eq!(late[0]["issues"][0]["reason"], "geo");
    assert_eq!(late[0]["issues"][0]["rule"]["scope"], "nested");
    Ok(())
}

#[test]
fn classical_geo_checks_do_not_mix_valid_and_unavailable_providers() -> Result<()> {
    let temp = tempfile::tempdir()?;
    let work = temp.path().join("Working");
    std::fs::create_dir_all(&work)?;
    std::fs::write(
        work.join("categories.dat"),
        b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
    )?;
    let source = r#"geodata: {geosite-path: categories.dat, mmdb-path: absent-country, asn-path: absent-asn}
rule-providers:
  good: {type: inline, behavior: classical, payload: ['GEOSITE,test']}
  missing: {type: inline, behavior: classical, payload: ['GEOSITE,unavailable']}
  country: {type: inline, behavior: classical, payload: ['GEOIP,US,no-resolve']}
  asn: {type: inline, behavior: classical, payload: ['SRC-IP-ASN,15169']}
rules:
  - RULE-SET,good,REJECT
  - RULE-SET,missing,DIRECT
  - RULE-SET,country,REJECT
  - RULE-SET,asn,DIRECT
  - MATCH,DIRECT
"#;
    let early = simulate(source, &batch("example.org"), temp.path())?;
    assert_eq!(early[0]["policy"], "REJECT");
    assert_eq!(early[0]["issues"], json!([]));
    let hit = simulate(source, &batch("192.0.2.4"), temp.path())?;
    let issues = hit[0]["issues"].as_array().unwrap();
    assert_eq!(issues.len(), 3, "{hit}");
    for (i, issue) in issues.iter().enumerate() {
        assert_eq!(issue["rule"]["position"], i + 2);
        assert_eq!(issue["reason"], "geo");
    }
    Ok(())
}

#[test]
fn classical_mrs_requires_a_loaded_geo_index_even_when_the_file_exists() -> Result<()> {
    use meow_rules::mrs_parser::{write_ruleset_mrs, TYPE_CLASSICAL};
    let temp = tempfile::tempdir()?;
    let work = temp.path().join("Working");
    std::fs::create_dir_all(&work)?;
    std::fs::write(
        work.join("sites.mrs"),
        write_ruleset_mrs(TYPE_CLASSICAL, &["GEOSITE,test"])?,
    )?;
    std::fs::write(
        work.join("categories.dat"),
        b"\x0a\x17\x0a\x04test\x12\x0f\x08\x03\x12\x0bexample.org",
    )?;
    let yaml = r#"geodata: {geosite-path: categories.dat}
rule-providers:
  sites: {type: file, behavior: classical, format: mrs, path: sites.mrs}
rules: ['RULE-SET,sites,REJECT','MATCH,DIRECT']"#;
    let absent = simulate(yaml, &batch("example.org"), temp.path())?;
    assert_eq!(absent[0]["issues"][0]["reason"], "geo", "{absent}");
    let loaded = simulate(
        &yaml.replace("'MATCH,DIRECT'", "'GEOSITE,test,DIRECT','MATCH,DIRECT'"),
        &batch("example.org"),
        temp.path(),
    )?;
    assert_eq!(loaded[0]["policy"], "REJECT");
    assert_eq!(loaded[0]["issues"], json!([]));
    Ok(())
}

#[test]
fn doctor_classifies_parse_errors_and_platform_scoped_routes() -> Result<()> {
    let valid_codes = [
        "invalidYAML",
        "invalidDefinition",
        "duplicateName",
        "missingTarget",
        "missingProvider",
        "missingSubRule",
        "invalidRule",
        "duplicateRule",
        "shadowedRule",
        "unusedNode",
        "unusedGroup",
        "override",
        "controller",
        "managedTunnel",
        "invalidRoutes",
        "scopedRoutes",
    ];
    for (yaml, expected_code, expected_subject) in [
        ("mitm: null\nrules: ['MATCH,DIRECT']", "invalidDefinition", "mitm"),
        ("module: []\nrules: ['MATCH,DIRECT']", "invalidDefinition", "module"),
        ("script: []\nrules: ['MATCH,DIRECT']", "invalidDefinition", "script"),
        (
            "base: &b {mitm: null}\n<<: *b\nrules: ['MATCH,DIRECT']",
            "invalidDefinition",
            "mitm",
        ),
        (
            "proxy-providers: {p: {type: http, url: 'https://example.test/p', path: '../escape'}}\nrules: ['MATCH,DIRECT']",
            "invalidDefinition",
            "proxy-providers",
        ),
        (
            "rule-providers: {r: {type: http, behavior: domain, url: 'https://example.test/r', path: 'ui/x.js'}}\nrules: ['MATCH,DIRECT']",
            "invalidDefinition",
            "rule-providers",
        ),
        (
            "geodata: {mmdb-path: ui/evil.js}\nrules: ['MATCH,DIRECT']",
            "invalidDefinition",
            "geodata",
        ),
        (
            "subscriptions: [{name: s, url: 'https://example.test/s'}]\nrules: ['MATCH,DIRECT']",
            "invalidDefinition",
            "subscriptions",
        ),
        ("tun: {dns-mode: bogus}\nrules: ['MATCH,DIRECT']", "invalidRoutes", "tun"),
        (
            "proxycat-ios-route-mode: bogus\nrules: ['MATCH,DIRECT']",
            "invalidRoutes",
            "proxycat-ios-route-mode",
        ),
    ] {
        let findings = doctor(yaml, &json!({}))?;
        let list = findings.as_array().unwrap();
        assert!(
            list.iter()
                .all(|f| valid_codes.contains(&f["code"].as_str().unwrap_or_default())),
            "{yaml}: {list:?}"
        );
        assert!(
            list.iter()
                .any(|f| f["code"] == expected_code && f["subject"] == expected_subject),
            "{yaml}: {list:?}"
        );
        if expected_code != "invalidRoutes" {
            assert!(
                !list.iter().any(|f| f["code"] == "invalidRoutes"),
                "{yaml} misclassified as invalidRoutes: {list:?}"
            );
        }
    }

    // Valid scoped iOS routes should emit ONLY scopedRoutes (no duplicate or invalidRoutes).
    let scoped = doctor(
        "proxycat-ios-route-mode: profile\ntun: {route-address: [192.0.2.1/32]}",
        &json!({}),
    )?;
    let codes: Vec<_> = scoped
        .as_array()
        .unwrap()
        .iter()
        .map(|f| f["code"].as_str().unwrap())
        .collect();
    assert_eq!(codes, vec!["scopedRoutes"]);
    Ok(())
}
