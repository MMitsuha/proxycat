use super::*;

const PROFILE: &str = r#"# local settings
mode: rule
proxies:
  - {name: "A", type: socks5, server: 192.0.2.1, port: 1080, password: "000123"}
proxy-groups:
  - {name: "选组", type: select, proxies: [A, DIRECT]}
rules:
  - DOMAIN,api.example.test,选组
  - MATCH,DIRECT
"#;

#[test]
fn rename_only_rewrites_policy_references() -> Result<()> {
    let src=format!("{PROFILE}sub-rules:\n  A:\n    - DOMAIN,A,A # policy\n    - IP-CIDR,192.0.2.0/24, A ,no-resolve\n    - DOMAIN-REGEX,^a{{1,2}}$,A\n    - AND,((NETWORK,tcp),(DOMAIN,A)),A\n    - MATCH,A\n");
    let out = apply(
        &src,
        &json!({"originalName":"A","fields":{"name":"New","port":"8443"}}),
    )?;
    assert!(out.contains("proxies: [New, DIRECT]"));
    assert!(out.contains("DOMAIN,A,New # policy"));
    assert!(out.contains("IP-CIDR,192.0.2.0/24, New ,no-resolve"));
    assert!(out.contains("DOMAIN-REGEX,^a{1,2}$,New"));
    assert!(out.contains("AND,((NETWORK,tcp),(DOMAIN,A)),New"));
    assert!(out.contains("  A:\n"));
    assert!(out.contains("MATCH,New"));
    assert!(out.contains("port: 8443, password: \"000123\""));
    Ok(())
}

use base64::{engine::general_purpose as b64, Engine as _};
const ID: &str = "17ca6a90-a74a-4c9b-b210-114056d92304";
const PUBLIC_KEY: &str = "ppQ9FwLrLIa0AOrp1WvcyiaQ37vg2WSy_CD4bIdiTUw";

fn validate(source: &str) -> Result<()> {
    let root = tempfile::tempdir()?;
    let (raw, _) = crate::profile::parse(source, &Default::default(), false)?;
    crate::profile::validate(raw, root.path())
}

#[test]
fn schema_tracks_compiled_adapters() -> Result<()> {
    let schema = dispatch("nodes.schema", &json!({}))?;
    for kind in [
        "direct",
        "dns",
        "rematch",
        "ss",
        "snell",
        "trojan",
        "vless",
        "vmess",
        "http",
        "socks5",
        "hysteria2",
        "anytls",
        "tuic",
        "wireguard",
        "masque",
        "trusttunnel",
    ] {
        let fields = schema[kind].as_array().context("Missing protocol")?;
        assert!(fields
            .iter()
            .any(|field| field["key"] == "name" && field["required"] == true));
        assert_eq!(
            fields
                .iter()
                .map(|f| &f["key"])
                .collect::<HashSet<_>>()
                .len(),
            fields.len()
        );
        let probe = meow_config::proxy_parser::parse_proxy(
            &serde_json::from_value(json!({"name":"Test","type":kind}))?,
            false,
        );
        if let Err(message) = probe {
            assert!(
                !message.contains("not compiled") && !message.contains("unsupported proxy type"),
                "{kind}: {message}"
            );
        }
    }
    for kind in [
        "easytier",
        "gost-relay",
        "hysteria",
        "mieru",
        "openvpn",
        "reject",
        "shadowquic",
        "ssh",
        "ssr",
        "sudoku",
        "tailscale",
        "zerotier",
    ] {
        assert!(schema.get(kind).is_none());
        let probe = meow_config::proxy_parser::parse_proxy(
            &serde_json::from_value(json!({"name":"Test","type":kind}))?,
            false,
        );
        let msg = probe.err().context("Unsupported protocol accepted")?;
        assert!(
            msg.contains(if kind == "tailscale" {
                "not compiled"
            } else {
                "unsupported proxy type"
            }),
            "{kind}: {msg}"
        );
        assert!(apply("mode: rule", &json!({"fields":{"name":"Test","type":kind}})).is_err());
    }
    let opts = schema["vless"].as_array().unwrap();
    assert!(opts
        .iter()
        .any(|f| f["key"] == "ws-opts" && f["children"][0]["key"] == "path"));
    Ok(())
}

#[test]
fn typed_update_preserves_nested_comments_and_unknown_keys() -> Result<()> {
    let source = r#"# user settings
proxies:
  - name: Lab
    type: vless
    server: edge.example # endpoint
    port: 443
    uuid: 17ca6a90-a74a-4c9b-b210-114056d92304
    udp: true
    ws-opts:
      headers:
        X-Test: "001" # keep nested comment
      path: /old
    future-option: "001"
    untouched: [001, "002"] # preserve exactly
    alpn: [h2]
rules:
  - MATCH,DIRECT
"#;
    let catalog = dispatch("nodes.catalog", &json!({"yaml":source}))?;
    let fields = &catalog["nodes"][0];
    assert_eq!(fields["future-option"], "\"001\"");
    assert_eq!(fields["alpn"], "[\"h2\"]");
    assert_eq!(fields["udp"], "true");
    let changed = apply(
        source,
        &json!({"originalName":"Lab","fields":{
            "udp":"false","ws-opts":r#"{"headers":{"X-Test":"001"},"path":"/new"}"#,
            "future-option":r#"[1,"02",false,18446744073709551615]"#,"alpn":null,
            "server":"new.example","tls":"true"
        }}),
    )?;
    for part in [
        "# user settings",
        "new.example # endpoint",
        "X-Test: \"001\" # keep nested comment",
        "untouched: [001, \"002\"] # preserve exactly",
    ] {
        assert!(changed.contains(part), "{changed}");
    }
    let doc = document::mapping(&changed)?;
    let node = &doc["proxies"][0];
    assert!(node.get("alpn").is_none());
    assert_eq!(node["udp"], false);
    assert_eq!(node["tls"], true);
    assert_eq!(node["ws-opts"]["path"], "/new");
    assert_eq!(node["future-option"], json!([1, "02", false, u64::MAX]));
    Ok(())
}

#[test]
fn malformed_drafts_and_ambiguous_names_fail_closed() {
    for fields in [
        json!({"port":"0"}),
        json!({"port":"65536"}),
        json!({"name":"选组"}),
        json!({"name":null}),
        json!({"type":"http"}),
        json!({"udp":"off"}),
        json!({"name":"a,b"}),
    ] {
        assert!(apply(PROFILE, &json!({"originalName":"A","fields":fields})).is_err());
    }
    for fields in [
        json!({"ws-opts":"[]"}),
        json!({"alpn":"{}"}),
        json!({"future":"- a"}),
    ] {
        assert!(apply(
            &PROFILE.replace("socks5", "trojan"),
            &json!({"originalName":"A","fields":fields})
        )
        .is_err());
    }
    assert!(apply(PROFILE, &json!({"originalName":"Missing","fields":{}})).is_err());
    assert!(apply(
        PROFILE,
        &json!({"group":"Missing","fields":{"type":"direct","name":"B"}})
    )
    .is_err());
    for yaml in [
        PROFILE.replace("\"000123\"", "000123"),
        PROFILE.replace("socks5", "custom"),
        PROFILE.replace(
            "rules:",
            "  - {name: 选组, type: select, proxies: [DIRECT]}\nrules:",
        ),
        format!("{PROFILE}---\nmode: rule"),
        "proxies: [not-a-map]".into(),
    ] {
        assert!(
            dispatch("nodes.catalog", &json!({"yaml":yaml})).is_err(),
            "{yaml}"
        );
    }
}

#[test]
fn shared_values_are_immutable_but_untouched_aliases_survive() -> Result<()> {
    let src="headers: &defaults {Host: host.example}\nproxies:\n  - {name: A, type: vless, ws-opts: {headers: *defaults, path: /old}}\n";
    let change = |host: &str| {
        apply(
            src,
            &json!({"originalName":"A","fields":{"ws-opts":json!({"headers":{"Host":host},"path":"/new"}).to_string()}}),
        )
    };
    let out = change("host.example")?;
    assert!(out.contains("headers: *defaults"));
    assert!(out.contains("/new"));
    assert!(change("other.example").is_err());
    let anchored = PROFILE.replace("- {name: \"A\"", "- &node {name: \"A\"");
    assert!(apply(
        &anchored,
        &json!({"originalName":"A","fields":{"port":"999"}})
    )
    .is_err());
    assert!(merge::merge(&[json!("mode: rule"), json!(anchored)]).is_err());
    let alias = PROFILE
        .replace("name: \"A\"", "name: &a A")
        .replace("[A, DIRECT]", "[*a, DIRECT]");
    assert!(apply(&alias, &json!({"originalName":"A","fields":{"name":"B"}})).is_err());
    Ok(())
}

#[test]
fn manual_endpointless_nodes_and_nullable_sections_round_trip() -> Result<()> {
    for src in [
        "mode: rule",
        "proxies: # keep\nrules: ['MATCH,DIRECT']",
        "proxies: null # keep",
        "{proxies: [], rules: ['MATCH,DIRECT']}",
        "proxies:\n- {name: X, type: direct}\n",
    ] {
        let out = apply(
            src,
            &json!({"fields":{"name":"Local route","type":"direct","tfo":"false","ip-version":"ipv4"}}),
        )?;
        assert!(out.contains("tfo: false"), "{out}");
        if src.contains("# keep") {
            assert!(out.contains("# keep"));
        }
        validate(&out)?;
    }
    let src = PROFILE.replace('\n', "\r\n");
    let out = apply(
        &src,
        &json!({"originalName":"A","fields":{"port":"2080","password":"01234"}}),
    )?;
    assert_eq!(out, src.replace("1080", "2080").replace("000123", "01234"));
    Ok(())
}

#[test]
fn import_template_and_patch_without_losing_transport() -> Result<()> {
    let imported = dispatch(
        "nodes.parse",
        &json!({"link":"trojan://demo@edge.example:443?type=ws&path=%2Fedge#EdgeNode"}),
    )?;
    let src="proxy-groups: [{name: Select, type: select, proxies: [DIRECT]}]\nrules: ['MATCH,Select'] # keep";
    let first = apply(
        src,
        &json!({"template":imported["template"],"group":"Select","fields":{"name":"Edge-HK"}}),
    )?;
    let next = apply(
        &first,
        &json!({"originalName":"Edge-HK","fields":{"port":"8443","udp":null}}),
    )?;
    let doc = document::mapping(&next)?;
    assert_eq!(doc["proxies"][0]["ws-opts"]["path"], "/edge");
    assert_eq!(doc["proxies"][0]["port"], 8443);
    assert_eq!(
        doc["proxy-groups"][0]["proxies"],
        json!(["DIRECT", "Edge-HK"])
    );
    assert!(next.contains("# keep"));
    validate(&next)
}

#[test]
fn shadowrocket_vless_round_trips_through_core() -> Result<()> {
    for (scheme, cipher, host, enc) in [
        ("vless\\", "", "edge.example", b64::STANDARD_NO_PAD),
        ("vless", "auto", "[2001:db8::1]", b64::URL_SAFE),
        ("vless", "none", "edge.example", b64::STANDARD),
    ] {
        let payload = enc.encode(format!("{cipher}:{ID}@{host}:443"));
        let link=format!(" \n{scheme}://{payload}?remarks=HK-Reality+Example&tls=1&peer=front.example&udp=1&xtls=2&pbk={PUBLIC_KEY}&sid=001122334455\n ");
        let draft = dispatch("nodes.parse", &json!({"link":link}))?;
        let f = &draft["fields"];
        assert_eq!(f["name"], "HK-Reality Example");
        assert_eq!(f["server"], host.trim_matches(['[', ']']));
        assert_eq!(f["uuid"], ID);
        assert_eq!(f["flow"], "xtls-rprx-vision");
        assert_eq!(f["client-fingerprint"], "chrome");
        let explicit = links::parse(&format!("{}&fp=firefox", link.trim()))?;
        assert_eq!(explicit["client-fingerprint"], "firefox");
        assert_eq!(f["servername"], "front.example");
        assert_eq!(f["tls"], "true");
        assert_eq!(f["udp"], "true");
        assert_eq!(
            f["reality-opts"],
            json!({"public-key":PUBLIC_KEY,"short-id":"001122334455"}).to_string()
        );
        let profile = apply(
            "mode: rule",
            &json!({"template":draft["template"],"fields":{}}),
        )?;
        validate(&profile)?;
    }
    Ok(())
}

#[test]
fn ss_vmess_and_url_credentials() -> Result<()> {
    let url = links::parse("https://my%40user:p%3A%2Fword@edge.example:8443#Office")?;
    assert_eq!(url["username"], "my@user");
    assert_eq!(url["password"], "p:/word");
    assert_eq!(url["tls"], true);
    assert!(url.get("skip-cert-verify").is_none());
    let cred = b64::URL_SAFE_NO_PAD.encode("aes-128-gcm:000123");
    let ss=links::parse(&format!("ss://{cred}@edge.example:443/?plugin=obfs-local%3Bobfs%3Dtls%3Bobfs-host%3Dfront.example#Office"))?;
    assert_eq!(ss["password"], "000123");
    assert_eq!(ss["plugin-opts"]["host"], "front.example");
    let data = json!({"add":"edge.example","id":ID,"port":"443","ps":"VM","net":"ws","path":"/vm","host":"front.example","aid":"0","tls":"tls"});
    let vm = links::parse(&format!(
        "vmess://{}",
        b64::STANDARD.encode(data.to_string())
    ))?;
    assert_eq!(vm["ws-opts"]["headers"]["Host"], "front.example");
    assert_eq!(vm["alterId"], 0);
    assert_eq!(vm["tls"], true);
    for node in [
        ss,
        vm,
        url,
        links::parse(&format!(
            "vless://{ID}@edge.example:443?security=tls&type=grpc&serviceName=hello"
        ))?,
        links::parse("socks5://user:pass@edge.example:1080")?,
        links::parse("hy2://demo@edge.example?sni=front.example")?,
        links::parse("anytls://demo@edge.example:443")?,
        links::parse(&format!(
            "tuic://{ID}:demo@edge.example:443?congestion_control=cubic"
        ))?,
    ] {
        let profile = apply(
            "mode: rule",
            &json!({"template":node.to_string(),"fields":{}}),
        )?;
        validate(&profile).with_context(|| format!("Failed {}", node["type"]))?;
    }
    Ok(())
}

#[test]
fn invalid_or_multiline_links_never_echo_credentials() {
    for link in [
        "something invalid",
        "trojan://secret@edge.example:0",
        "trojan://secret@edge.example:443\ntrojan://b@edge.example:443",
        "vless://d3Jvbmc=",
        "vless://secret@edge.example:443",
        "ss://secret@edge.example:443",
        "trojan://secret@edge.example:443?pinSHA256=secret",
        "tuic://secret@edge.example:443",
        "trojan://secret@edge.example:443?security=none",
    ] {
        let error = links::parse(link).unwrap_err();
        assert!(!format!("{error:#}").contains("secret"));
    }
}

#[test]
fn merge_groups_providers_subrules_and_order() -> Result<()> {
    let source = r#"# first
mixed-port: 7890
proxies:
  - {name: Alpha, type: direct}
proxy-groups:
  - {name: Select, type: select, proxies: [Alpha, DIRECT], use: [one]}
proxy-providers:
  one: {type: inline, payload: [{name: A, type: direct}]}
rules:
  - MATCH,DIRECT
"#;
    let second = r#"mixed-port: 9090
proxies:
  - {name: Alpha, type: http, server: duplicate.example, port: 80}
  - {name: Beta, type: direct}
proxy-groups:
  - {name: Select, type: select, proxies: [Beta, Alpha], use: [two]}
proxy-providers:
  one: {type: inline, payload: [{name: Duplicate, type: direct}]}
  two: {type: inline, payload: [{name: B, type: direct}]}
rule-providers:
  local: {type: inline, behavior: domain, payload: [example.org]}
sub-rules:
  filtered: ['RULE-SET,local,Select', 'MATCH,DIRECT']
rules:
  - SUB-RULE,(NETWORK,tcp),filtered
  - DOMAIN,a.test,Beta
  - DOMAIN,a.test,Beta
  - MATCH,DIRECT
  - MATCH,REJECT
"#;
    let out = merge::merge(&[source.into(), second.into()])?;
    assert!(out.starts_with("# first\nmixed-port: 7890"));
    assert!(out.contains("name: Beta"));
    assert!(!out.contains("duplicate.example"));
    assert!(out.contains("proxies: [Alpha, DIRECT, Beta]"));
    assert!(out.contains("use: [one, two]"));
    let doc = document::mapping(&out)?;
    assert_eq!(doc["proxy-providers"]["one"]["payload"][0]["name"], "A");
    assert_eq!(doc["sub-rules"]["filtered"][0], "RULE-SET,local,Select");
    assert_eq!(
        doc["rules"],
        json!([
            "SUB-RULE,(NETWORK,tcp),filtered",
            "DOMAIN,a.test,Beta",
            "MATCH,DIRECT",
            "MATCH,REJECT"
        ])
    );
    validate(&out)
}

#[test]
fn merge_never_accepts_reserved_fields_or_inheritance() {
    for bad in [
        "mitm: null",
        "module: []",
        "surge-mitm: {}",
        "script: null",
        "surge-modules: []",
        "modules: []",
        "proxies: &p []\ncopy: *p",
        "base: &base {proxies: []}\n<<: *base",
        "rules: {}",
        "- invalid",
        "rules: []\nrules: []",
    ] {
        assert!(
            merge::merge(&["mode: rule".into(), bad.into()]).is_err(),
            "{bad}"
        );
    }
}

#[test]
fn edits_dns_and_dialers_without_replacing_sni_or_credentials() -> Result<()> {
    let source = r#"proxies:
  - {name: A, type: direct}
  - {name: chained, type: trojan, server: edge.example, port: 443, dialer-proxy: A, password: A}
dns:
  nameserver: ["1.1.1.1#A", "tls://8.8.8.8#A"]
  nameserver-policy:
    'example.org': "https://dns.example/dns-query?proxy=A"
rules:
  - MATCH,A
"#;
    let out = apply(
        source,
        &json!({"originalName":"A","fields":{"name":"New route"}}),
    )?;
    let doc = document::mapping(&out)?;
    assert_eq!(doc["proxies"][1]["dialer-proxy"], "New route");
    assert_eq!(doc["proxies"][1]["password"], "A");
    assert_eq!(doc["dns"]["nameserver"][0], "1.1.1.1#New route");
    assert_eq!(doc["dns"]["nameserver"][1], "tls://8.8.8.8#A");
    assert_eq!(
        doc["dns"]["nameserver-policy"]["example.org"],
        "https://dns.example/dns-query?proxy=New%20route"
    );
    Ok(())
}

#[test]
fn preserve_comments_when_moving_fallback_and_deduplicating() -> Result<()> {
    let base =
        "rules:\n  - MATCH,DIRECT # last\n  - 'DOMAIN,x.test,REJECT' # first\n  - MATCH,DIRECT";
    let result = merge::merge(&[base.into(), "rules: ['DOMAIN,y.test,DIRECT']".into()])?;
    assert!(result.contains("'DOMAIN,x.test,REJECT' # first"));
    assert!(result.contains("MATCH,DIRECT # last"));
    assert_eq!(result.matches("MATCH,DIRECT").count(), 1);
    assert!(result.find("DOMAIN,y.test,DIRECT") < result.find("MATCH,DIRECT"));
    Ok(())
}

#[test]
fn remove_and_insert_in_one_flow_mapping() -> Result<()> {
    let out = apply(
        PROFILE,
        &json!({"originalName":"A","fields":{"password":null,"udp":"false"}}),
    )?;
    let doc = document::mapping(&out)?;
    assert_eq!(doc["proxies"][0]["udp"], false);
    assert!(doc["proxies"][0].get("password").is_none());
    Ok(())
}

#[test]
fn prepend_specific_rules_to_flow_sequence() -> Result<()> {
    let result = merge::merge(&[
        "rules: ['MATCH,DIRECT']".into(),
        "rules: ['DOMAIN,example.org,REJECT']".into(),
    ])?;
    assert_eq!(
        document::mapping(&result)?["rules"],
        json!(["DOMAIN,example.org,REJECT", "MATCH,DIRECT"])
    );
    Ok(())
}

#[test]
fn cannot_guess_target_in_an_unknown_rule() {
    let source = PROFILE.replace("MATCH,DIRECT", "UNKNOWN,x,A,extra");
    assert!(apply(&source, &json!({"originalName":"A","fields":{"name":"B"}})).is_err());
}

#[test]
fn rename_sub_rule_fallback_without_touching_block_or_flag_names() -> Result<()> {
    let source = r#"proxies: [{name: src, type: direct}]
rules:
  - SUB-RULE,(NETWORK,tcp),src, src
  - DOMAIN,src,src,no-resolve
  - IP-CIDR,192.0.2.0/24,DIRECT,src
sub-rules:
  src: ['SUB-RULE,(DOMAIN,src),nested,src']
  nested: ['DOMAIN-REGEX,^a{1,2}$,src']
"#;
    let output = apply(
        source,
        &json!({"originalName":"src","fields":{"name":"New"}}),
    )?;
    assert!(output.contains("SUB-RULE,(NETWORK,tcp),src, New"));
    assert!(output.contains("DOMAIN,src,New,no-resolve"));
    assert!(output.contains("IP-CIDR,192.0.2.0/24,DIRECT,src"));
    assert!(output.contains("src: ['SUB-RULE,(DOMAIN,src),nested,New']"));
    assert!(output.contains("DOMAIN-REGEX,^a{1,2}$,New"));
    validate(&output)
}

#[test]
fn ss_plugin_rejects_headers_collision_without_panicking() -> Result<()> {
    let cred = b64::URL_SAFE_NO_PAD.encode("aes-128-gcm:pass");
    for bad_opts in [
        "v2ray-plugin;headers=x;header=Host:a",
        "v2ray-plugin;header=Host:a;headers=x",
        "v2ray-plugin;headers=x",
        "v2ray-plugin;header=:a",
    ] {
        let link = format!(
            "ss://{cred}@edge.example:443/?plugin={}",
            urlencoding::encode(bad_opts)
        );
        assert!(links::parse(&link).is_err(), "{bad_opts}");
    }
    let ok_opts = "v2ray-plugin;header=Host:front.example;header=X-Test:1";
    let link = format!(
        "ss://{cred}@edge.example:443/?plugin={}",
        urlencoding::encode(ok_opts)
    );
    let parsed = links::parse(&link)?;
    assert_eq!(
        parsed["plugin-opts"]["headers"],
        json!({"Host": "front.example", "X-Test": "1"})
    );
    let no_headers = links::parse(&format!(
        "ss://{cred}@edge.example:443/?plugin={}",
        urlencoding::encode("v2ray-plugin;tls;host=front.example")
    ))?;
    assert!(no_headers["plugin-opts"].get("headers").is_none());
    Ok(())
}

#[test]
fn schema_excludes_interface_name_and_routing_mark() -> Result<()> {
    let schema = dispatch("nodes.schema", &json!({}))?;
    for (kind, fields) in schema.as_object().context("Expected schema object")? {
        for field in fields.as_array().context("Expected field array")? {
            let key = field["key"].as_str().unwrap_or_default();
            assert!(
                key != "interface-name" && key != "routing-mark",
                "{kind} unexpectedly exposes {key}"
            );
        }
    }
    Ok(())
}

#[test]
fn remove_inline_first_and_following_keys_in_block_mapping() -> Result<()> {
    let source = r#"proxies:
  - alpn: [h2]
    udp: true
    tfo: true
    name: Lab # keep name comment
    type: direct
rules:
  - MATCH,DIRECT
"#;
    let out = apply(
        source,
        &json!({
            "originalName": "Lab",
            "fields": {
                "alpn": null,
                "udp": null,
                "tfo": null,
                "ip-version": "ipv4"
            }
        }),
    )?;
    assert!(out.contains("# keep name comment"), "{out}");
    let doc = document::mapping(&out)?;
    let node = &doc["proxies"][0];
    assert_eq!(node["name"], "Lab");
    assert_eq!(node["type"], "direct");
    assert_eq!(node["ip-version"], "ipv4");
    assert!(node.get("alpn").is_none());
    assert!(node.get("udp").is_none());
    assert!(node.get("tfo").is_none());
    validate(&out)?;

    // Also test removing first two keys while modifying the third key in the same save.
    let edited = apply(
        source,
        &json!({
            "originalName": "Lab",
            "fields": {
                "alpn": null,
                "udp": null,
                "tfo": "false"
            }
        }),
    )?;
    let doc2 = document::mapping(&edited)?;
    assert!(doc2["proxies"][0].get("alpn").is_none());
    assert!(doc2["proxies"][0].get("udp").is_none());
    assert_eq!(doc2["proxies"][0]["tfo"], false);
    validate(&edited)
}
