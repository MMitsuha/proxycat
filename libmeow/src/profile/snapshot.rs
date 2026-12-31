use super::{
    default_proxy_provider_path, default_rule_provider_path, parse, NetworkPlan, Settings,
};
use anyhow::{ensure, Context, Result};
use meow_config::raw::RawConfig;
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    fs::File,
    io::Read,
    path::{Component, Path},
};

#[derive(Deserialize)]
struct ProfileEntry {
    id: String,
    #[serde(rename = "fileName")]
    name: String,
}

pub struct Candidate {
    pub settings: Settings,
    pub plan: NetworkPlan,
    pub raw: RawConfig,
    pub uncached_http_providers: HashSet<String>,
    pub modules: Vec<u8>,
    pub revision: Revision,
}

// Allow for traffic and the live session while building a replacement.
// The multipliers estimate parser nodes, decoded strings and routing tables.
// They are admission heuristics, not device-specific memory guarantees.
pub(super) struct Budget(u64);

impl Budget {
    pub(super) fn new(available: u64) -> Result<Self> {
        let mut budget = Self(available);
        budget.charge(6 << 20, 1)?;
        Ok(budget)
    }

    fn charge(&mut self, bytes: u64, expansion: u64) -> Result<()> {
        self.0 = self
            .0
            .checked_sub(bytes.saturating_mul(expansion))
            .context("RELOAD_MEMORY")?;
        Ok(())
    }

    // Remember classical HTTP cache misses during the existing size check,
    // before build_config can download a candidate's first payload.
    pub(super) fn providers(&mut self, root: &Path, raw: &RawConfig) -> Result<HashSet<String>> {
        let dir = root.join("Working").canonicalize().ok();
        let mut uncached_http_providers = HashSet::new();
        // Match meow-config's implicit cache names. Uncached remote payloads
        // have no known size yet. Never fetch them during this preflight.
        let mut charge = |kind: &str, path: Option<&str>, default: String| -> Result<bool> {
            let Some(dir) = &dir else { return Ok(false) };
            if matches!(kind, "file" | "http") {
                if let Ok(path) = dir.join(path.unwrap_or(&default)).canonicalize() {
                    ensure!(path.starts_with(dir), "Invalid provider path");
                    let info = path.metadata()?;
                    if info.is_file() {
                        self.charge(info.len(), 6)?;
                        return Ok(true);
                    }
                }
            }
            Ok(false)
        };
        for (name, provider) in raw.rule_providers.iter().flatten() {
            let cached = charge(
                &provider.provider_type,
                provider.path.as_deref(),
                default_rule_provider_path(name),
            )?;
            if !cached
                && provider.provider_type == "http"
                && provider.behavior.eq_ignore_ascii_case("classical")
            {
                uncached_http_providers.insert(name.clone());
            }
        }
        for (name, provider) in raw.proxy_providers.iter().flatten() {
            charge(
                &provider.provider_type,
                provider.path.as_deref(),
                default_proxy_provider_path(name),
            )?;
        }
        Ok(uncached_http_providers)
    }
}

// Stat the same descriptor we read. In-place growth must not bypass the
// size check, and an atomic replacement must not change the admitted file.
pub(super) struct Source {
    file: File,
    len: u64,
}

impl Source {
    pub(super) fn open(path: &Path, max: u64) -> Result<Self> {
        let (file, info) = crate::open_regular_file(path, max, "Invalid configuration file")?;
        Ok(Self {
            file,
            len: info.len(),
        })
    }

    fn read(mut self) -> Result<Vec<u8>> {
        let mut bytes = vec![0; self.len as usize];
        self.file.read_exact(&mut bytes)?;
        ensure!(self.file.read(&mut [0])? == 0, "Configuration size changed");
        Ok(bytes)
    }

    fn hash(self, digest: &mut Sha256) -> Result<()> {
        digest.update(self.len.to_be_bytes());
        let read = std::io::copy(&mut self.file.take(self.len + 1), digest)?;
        ensure!(read == self.len, "Configuration size changed");
        Ok(())
    }
}

fn catalog(root: &Path) -> Result<Option<Source>> {
    let path = root.join("surge.json");
    match path.symlink_metadata() {
        Ok(_) => Ok(Some(Source::open(&path, 8 << 20)?)),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

// The catalog writer publishes by atomic replacement. A stat of its inode
// and nanosecond timestamps avoids re-parsing megabytes every three seconds.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct CatalogStamp(u64, u64, u64, i64, i64, i64, i64);

pub fn catalog_stamp(root: &Path) -> Result<Option<CatalogStamp>> {
    use std::os::unix::fs::MetadataExt;
    match root.join("surge.json").symlink_metadata() {
        Ok(m) => {
            ensure!(m.is_file() && m.len() <= 8 << 20, "Invalid module catalog");
            Ok(Some(CatalogStamp(
                m.dev(),
                m.ino(),
                m.len(),
                m.mtime(),
                m.mtime_nsec(),
                m.ctime(),
                m.ctime_nsec(),
            )))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

pub fn module_digest(root: &Path, profile: &str) -> Result<[u8; 32]> {
    let bytes = match catalog(root)? {
        Some(source) => source.read()?,
        None => b"[]".to_vec(),
    };
    crate::surge::grant_digest(&bytes, profile)
}

pub fn settings(root: &Path) -> Result<Settings> {
    let s: Settings = serde_json::from_slice(
        &Source::open(&root.join("runtime_settings.json"), 1 << 20)?.read()?,
    )?;
    ensure!(s.log_level <= 4, "Invalid recording level");
    Ok(s)
}

pub struct Revision {
    file_name: String,
    digest: [u8; 32],
}

pub fn load(root: &Path, available: u64) -> Result<Candidate> {
    let mut budget = Budget::new(available)?;
    let profiles = root.join("Profiles");
    ensure!(!profiles.is_symlink(), "Invalid profiles directory");
    let prefs = Source::open(&root.join("runtime_settings.json"), 1 << 20)?;
    let index = Source::open(&profiles.join("index.json"), 8 << 20)?;
    let modules = catalog(root)?;
    budget.charge(prefs.len, 4)?;
    budget.charge(index.len, 6)?;
    if let Some(file) = &modules {
        budget.charge(file.len, 6)?;
    }

    let prefs = prefs.read()?;
    let settings: Settings = serde_json::from_slice(&prefs)?;
    ensure!(settings.log_level <= 4, "Invalid recording level");
    let id =
        uuid::Uuid::parse_str(&settings.active_id).context("Select a profile before connecting")?;
    let index = index.read()?;
    let entries: Vec<ProfileEntry> = serde_json::from_slice(&index)?;
    let mut found = entries
        .into_iter()
        .filter(|e| uuid::Uuid::parse_str(&e.id).ok() == Some(id));
    let entry = found.next().context("Selected profile is missing")?;
    let mut parts = Path::new(&entry.name).components();
    ensure!(
        found.next().is_none()
            && matches!(parts.next(), Some(Component::Normal(_)))
            && parts.next().is_none(),
        "Invalid profile index"
    );
    let yaml = Source::open(&profiles.join(&entry.name), 32 << 20)?;
    budget.charge(yaml.len, 12)?;
    let yaml = yaml.read()?;
    let modules = match modules {
        Some(file) => file.read()?,
        None => b"[]".to_vec(),
    };
    let mut digest = Sha256::new();
    for data in [&prefs, &index, &yaml, &modules] {
        digest.update((data.len() as u64).to_be_bytes());
        digest.update(data);
    }
    drop((prefs, index));
    let (raw, plan) = parse(
        std::str::from_utf8(&yaml)?,
        &settings,
        cfg!(target_os = "ios"),
    )?;
    let uncached_http_providers = budget.providers(root, &raw)?;
    Ok(Candidate {
        uncached_http_providers,
        settings,
        plan,
        raw,
        modules,
        revision: Revision {
            file_name: entry.name,
            digest: digest.finalize().into(),
        },
    })
}

// Recheck the snapshot after provider loads and again before starting the
// packet flow. Stream the admitted files instead of decoding a second copy
// of a potentially much larger replacement while the candidate is resident.
pub fn unchanged(root: &Path, revision: &Revision) -> Result<()> {
    let profiles = root.join("Profiles");
    ensure!(!profiles.is_symlink(), "Invalid profiles directory");
    let mut digest = Sha256::new();
    Source::open(&root.join("runtime_settings.json"), 1 << 20)?.hash(&mut digest)?;
    Source::open(&profiles.join("index.json"), 8 << 20)?.hash(&mut digest)?;
    Source::open(&profiles.join(&revision.file_name), 32 << 20)?.hash(&mut digest)?;
    if let Some(catalog) = catalog(root)? {
        catalog.hash(&mut digest)?;
    } else {
        digest.update(2u64.to_be_bytes());
        digest.update(b"[]");
    }
    ensure!(
        <[u8; 32]>::from(digest.finalize()) == revision.digest,
        "Configuration changed during preparation. Try again."
    );
    Ok(())
}
