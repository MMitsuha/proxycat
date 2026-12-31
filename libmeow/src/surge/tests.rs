use super::*;

const ID: &str = "BB4BA329-3C2C-4F94-9FEE-E8BCDB7C1C3E";

#[test]
fn inspection_keeps_defaults_across_all_argument_declarations() {
    let source = "\u{feff}#!arguments=site:old.test, extra:abc:def\n\
                  #!name=Example\n#! ArGuMeNtS = target : REJECT, optional\n\
                  [Rule]\nDOMAIN,{{{site}}},{{{target}}}\n#!arguments=ignored:1";
    let review = dispatch(
        "surge.inspect",
        &json!({"source":source,"values":{"site":"new.test"}}),
        Path::new("/"),
    )
    .unwrap();
    assert_eq!(
        review["arguments"],
        json!({"site":"old.test","target":"REJECT","extra":"abc:def","optional":""})
    );
    assert_eq!(review["rules"], json!(["DOMAIN,new.test,REJECT"]));
}

#[test]
fn only_native_sections_are_admitted() {
    for input in [
        "mitm: {enable: true}",
        "[URL Rewrite]\n^https://example.test - reject",
        "[Script]\ntask = type=cron, script-path=task.js",
        "[Host]\na = b",
        "[MITM]\nhostname = %INSERT%",
        "[Script]\n[Rule]\nDOMAIN,example.test,DIRECT",
        "[MITM]\nhostname = api.example.test\nskip-server-cert-verify = true",
        "#!system=linux\n[Rule]\nDOMAIN,example.test,DIRECT",
        "[MITM]\nca-p12 = external",
        "[Header Rewrite]\n[ header-del X-Test",
        "[Header Rewrite]\n. header-add Host test",
    ] {
        assert!(
            dispatch("surge.inspect", &json!({"source":input}), Path::new("/")).is_err(),
            "{input}"
        );
    }
}

#[test]
fn review_displays_only_the_effective_host_order() {
    let text = "[MITM]\nhostname = old.test\nhostname = *.test\nhostname = %INSERT% -skip.test,other.test\nhostname = %APPEND% example.test:8443";
    let result = dispatch("surge.inspect", &json!({"source":text}), Path::new("/")).unwrap();
    assert_eq!(
        result["hosts"],
        json!(["-skip.test", "other.test", "*.test", "example.test:8443"])
    );
}

#[test]
fn policy_and_scope_require_approval() {
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("Private")).unwrap();
    let cert = identity::identity(root.path(), true).unwrap();
    let mut m = json!({"id":ID,"source":"[MITM]\nhostname = %APPEND% -skip.example.test, *.example.test\n[Header Rewrite]\nhttp-request ^https://api header-add X-Demo yes\n[Rule]\nDOMAIN,example.test,REJECT", "enabled":true,"profileID":ID});
    let raw = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
    let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
    let eval = |m: &Value, id: &str, grant: Option<&str>| {
        let mut rules = vec![];
        let (https, _) = apply(
            root.path(),
            &serde_json::to_vec(&[m]).unwrap(),
            id,
            grant,
            &cfg.proxies,
            &mut rules,
        )?;
        anyhow::Ok((rules, https))
    };
    let grant = |m: &Value, fingerprint: &Value| {
        dispatch(
            "surge.grant",
            &json!({"catalog":[m],"profileID":ID,"caFingerprint":fingerprint}),
            root.path(),
        )
    };
    assert!(eval(&m, ID, None).is_err());
    assert!(eval(&m, "", None).unwrap().0.is_empty());
    m["allowPolicy"] = json!(true);
    m["allowHTTPS"] = json!(true);
    assert!(eval(&m, ID, None).is_err());
    m["caFingerprint"] = cert["sha256"].clone();
    let wrong = json!("f".repeat(64));
    assert!(grant(&m, &wrong).is_err());
    let verified = grant(&m, &cert["sha256"]).unwrap();
    assert!(eval(&m, ID, None).is_err());
    let (rules, policy) = eval(&m, ID, verified.as_str()).unwrap();
    assert_eq!(rules[0].adapter(), "REJECT");
    let policy = policy.unwrap();
    assert!(policy.matches("api.example.test", 443));
    assert!(!policy.matches("skip.example.test", 443));
    assert!(!policy.matches("api.example.test", 80));
    // An internally consistent receipt still cannot authorize another
    // identity on disk.
    m["caFingerprint"] = wrong.clone();
    let other = grant(&m, &wrong).unwrap();
    assert!(eval(&m, ID, other.as_str()).is_err());
    m["enabled"] = json!(false);
    assert!(eval(&m, ID, None).unwrap().1.is_none());
}

#[test]
fn grant_digest_canonicalizes_uuid_case() {
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("Private")).unwrap();
    let cert = identity::identity(root.path(), true).unwrap();
    let upper = ID;
    let lower = ID.to_ascii_lowercase();
    let make = |id: &str, profile: &str| {
        json!({
            "id": id,
            "profileID": profile,
            "enabled": true,
            "allowPolicy": true,
            "allowHTTPS": true,
            "caFingerprint": cert["sha256"],
            "source": "[MITM]\nhostname = api.example.test\n[Rule]\nDOMAIN,example.test,DIRECT"
        })
    };
    let upper_record = make(upper, upper);
    let lower_record = make(&lower, &lower);
    let upper_bytes = serde_json::to_vec(&[&upper_record]).unwrap();
    let lower_bytes = serde_json::to_vec(&[&lower_record]).unwrap();
    assert_eq!(
        grant_digest(&upper_bytes, upper).unwrap(),
        grant_digest(&lower_bytes, &lower).unwrap()
    );
    assert_eq!(
        grant_digest(&upper_bytes, &lower).unwrap(),
        grant_digest(&lower_bytes, upper).unwrap()
    );
    let grant_lower = dispatch(
        "surge.grant",
        &json!({"catalog": [&lower_record], "profileID": lower, "caFingerprint": cert["sha256"]}),
        root.path(),
    )
    .unwrap();
    let raw = meow_config::parse_raw_yaml("rules: ['MATCH,DIRECT']").unwrap();
    let cfg = meow_config::rebuild_from_raw(&raw).unwrap();
    let mut rules = vec![];
    let (policy, _) = apply(
        root.path(),
        &upper_bytes,
        upper,
        grant_lower.as_str(),
        &cfg.proxies,
        &mut rules,
    )
    .unwrap();
    assert!(policy.is_some());
}
