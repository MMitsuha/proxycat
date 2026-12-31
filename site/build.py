"""Assemble the static documentation and its local assets using only Python."""
import re
import subprocess
from html import escape
from html.parser import HTMLParser
from pathlib import Path
from shutil import copy2, copytree, rmtree
from string import Template

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
OUT = ROOT / "build" / "pages"
NAV = {
    "index": "文档首页",
    "guide": "使用指南",
    "gallery": "界面截图",
    "meow": "meow-rs 配置",
    "mitm": "MITM 与模块",
}
DOCS = {
    "guide": ("book", "从安装、导入配置到建立连接，掌握两端常用操作与诊断工具。", "阅读指南"),
    "meow": ("sliders", "通过 YAML 编排代理组、DNS 与分流规则，了解换核与运行时覆盖。", "查看配置"),
    "mitm": ("shield", "管理本机根证书与原生 Surge 模块，设置分流和 HTTPS 头改写。", "了解模块"),
}
ICONS = {
    "book": '<path d="M12 5.5C9 3.6 5.6 3.6 2 4.5v14c3.6-.9 7-.9 10 1 3-1.9 6.4-1.9 10-1v-14c-3.6-.9-7-.9-10 1zm0 0v14"/>',
    "sliders": '<path d="M4 6h8m4 0h4M4 12h2m4 0h10M4 18h10m4 0h2"/><circle cx="14" cy="6" r="2"/><circle cx="8" cy="12" r="2"/><circle cx="16" cy="18" r="2"/>',
    "shield": '<path d="M12 2.5c2.9 2 5.4 3 8.4 3.5v5.9c0 4.6-3.2 7.4-8.4 10-5.3-2.6-8.4-5.4-8.4-10V6c3-.5 5.5-1.5 8.4-3.5z"/><path d="m8.5 12 2.5 2.5 4.5-5"/>',
    "arrow": '<path d="M4 12h15m-6-6 6 6-6 6"/>',
    "images": '<rect x="3" y="3" width="18" height="18" rx="3"/><circle cx="8" cy="8" r="1"/><path d="m3 17 5-5 4 4 4-6 5 7"/>',
    "external": '<path d="M5 19 19 5M6 5h13v13"/>',
    "github": '<path fill="currentColor" stroke="none" d="M12 .9a11.1 11.1 0 0 0-3.5 21.6c.5.1.7-.2.7-.5v-2.1c-2.9.6-3.5-1.2-3.5-1.2-.5-1.2-1.2-1.5-1.2-1.5-1-.7.1-.7.1-.7 1.1.1 1.7 1.1 1.7 1.1 1 1.7 2.6 1.2 3.1.9.1-.7.4-1.2.7-1.5-2.4-.3-4.9-1.2-4.9-5.4 0-1.2.4-2.2 1.1-2.9-.1-.3-.5-1.4.1-2.9 0 0 .9-.3 3.1 1.1a11 11 0 0 1 5.6 0c2.1-1.4 3-1.1 3-1.1.7 1.5.3 2.6.2 2.9.7.7 1.1 1.7 1.1 2.9 0 4.2-2.5 5.1-4.9 5.4.4.3.7 1 .7 2v3c0 .3.2.6.7.5A11.1 11.1 0 0 0 12 .9z"/>',
}
# Screenshot filenames match the app's 24 current Chinese-language gallery images.
SHOTS = {
    "日常使用与诊断": [
        ("dashboard", "仪表盘", "查看连接状态、实时速率与网站延迟。"),
        ("statistics", "流量统计", "按日期、节点、规则与网络类型查看流量分布。"),
        ("saved-logs", "已保存日志", "按会话时间查找历史日志。"),
        ("network-diagnostics", "网络诊断中心", "检测网络路径、系统与内核 DNS 以及 HTTPS 耗时。"),
        ("rule-test", "规则匹配测试", "离线模拟连接并查看完整匹配轨迹与跳过原因。"),
        ("profile-doctor", "配置体检", "按行检查重复或被遮挡的规则与引用问题。"),
    ],
    "配置与节点": [
        ("profiles", "配置列表", "查看本地配置、订阅用量与当前激活项。"),
        ("profile-import", "导入配置", "从文件、订阅链接或剪贴板导入 YAML。"),
        ("profile-actions", "配置操作", "打开配置的操作菜单，进入节点或模块管理。"),
        ("profile-editor", "YAML 编辑器", "编辑并用 meow-rs 校验 YAML 配置。"),
        ("profile-nodes", "管理节点", "查看当前配置中的本地节点。"),
        ("profile-node-import", "添加节点", "从分享链接填充协议与连接参数。"),
        ("profile-node-editor", "编辑节点", "修改协议选项并保存至配置。"),
        ("web-editor", "网页配置编辑器", "在同一局域网的电脑浏览器中编辑配置。"),
    ],
    "Surge 模块与 MITM": [
        ("modules", "Surge 模块", "管理全局和配置专属的原生 Surge 模块。"),
        ("module-editor", "模块编辑", "编辑并校验模块原文，按需授予分流或 HTTPS 权限。"),
        ("module-parameters", "模块参数与授权", "配置模块声明的参数并复核权限状态。"),
        ("module-impact", "权限与影响范围", "查看全局与配置专属模块的执行顺序和最终主机范围。"),
        ("module-review", "确认生效规则", "在启用、重排或禁用模块前复核合并后的生效规则。"),
        ("mitm-certificate", "MITM 证书", "生成本机根证书、核对指纹并检查系统信任状态。"),
        ("mitm-logs", "HTTPS 活动和抓包", "查看 MITM 命中事件并按需开启临时 HTTP 抓包。"),
    ],
    "系统设置": [
        ("settings", "设置", "管理通用、外观、Web UI、数据与存储和高级选项。"),
        ("auto-connect", "自动连接", "按网络类型与 Wi-Fi 名称设置连接动作。"),
        ("diagnostics", "内核与资源", "检查 meow-rs 版本、构建标识与内置地理资源。"),
    ],
}


def icon(name):
    return f'<svg aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">{ICONS[name]}</svg>'


def screenshot_card(shot, index, preview=False):
    slug, title, caption = shot
    target = f"gallery.html#shot-{slug}" if preview else f"assets/{slug}.png"
    attributes = "" if preview else f'id="shot-{slug}" data-shot'
    kind = "wide" if slug == "web-editor" else "portrait"
    return f'''<a class="shot {kind} tone-{index % 4}" href="{target}" {attributes}>
      <div class="shot-art"><img loading="lazy" src="assets/{slug}.png" alt="{title}截图"></div>
      <div class="shot-label"><strong>{title}</strong>{icon("external")}<p>{caption}</p></div></a>'''


def home():
    cards = []
    for slug, (symbol, intro, action) in DOCS.items():
        cards.append(f'''<a class="doc-card {slug}" href="{slug}.html">
          <span class="tile-icon">{icon(symbol)}</span><h3>{NAV[slug]}</h3>
          <p>{intro}</p><span class="card-action">{action} {icon("arrow")}</span></a>''')
    previews = [screenshot_card(shot, i, preview=True) for i, shot in enumerate(next(iter(SHOTS.values()))[:3])]
    return Template((HERE / "partials/home.html").read_text()).substitute(
        arrow=icon("arrow"), images=icon("images"), cards="".join(cards), previews="".join(previews)
    )


def gallery():
    groups = []
    links = []
    for i, (group, shots) in enumerate(SHOTS.items()):
        links.append(f'<a href="#group-{i}">{group}</a>')
        cards = "".join(screenshot_card(shot, n) for n, shot in enumerate(shots))
        groups.append(f'<section class="gallery-group" id="group-{i}"><h2>{group}</h2><div class="preview-grid">{cards}</div></section>')
    return f'''{crumb("界面截图")}<header class="page-title"><h1>界面截图</h1>
      <p>浏览中文版应用与网页编辑器的实际画面。点选截图可查看全图。</p></header>
      <nav class="pills" aria-label="截图分类">{"".join(links)}</nav>{"".join(groups)}
      <dialog id="viewer" aria-labelledby="viewer-title"><div class="viewer-head"><strong id="viewer-title"></strong>
      <form method="dialog"><button aria-label="关闭大图">关闭 ×</button></form></div><img alt=""></dialog>'''


class Headings(HTMLParser):
    """Read section links from the article itself so the contents stay in sync."""
    def __init__(self):
        super().__init__()
        self.items = []
        self.active = None

    def handle_starttag(self, tag, attrs):
        if tag == "h2":
            self.active = dict(attrs)["id"]
            self.items.append([self.active, ""])

    def handle_data(self, data):
        if self.active:
            self.items[-1][1] += data

    def handle_endtag(self, tag):
        if tag == "h2":
            self.active = None


def meow_version(root: Path = ROOT) -> str:
    """Read the pinned meow-rs version from the submodule manifest or libmeow/Cargo.lock."""
    manifest = root / "meow-rs" / "Cargo.toml"
    if manifest.is_file():
        section = manifest.read_text(encoding="utf-8").partition("[workspace.package]")[2].split("[", 1)[0]
        match = re.search(r'^version\s*=\s*"([^"]+)"', section, re.MULTILINE)
        if match:
            return match[1]
    lockfile = root / "libmeow" / "Cargo.lock"
    if lockfile.is_file():
        match = re.search(
            r'\[\[package\]\]\s*\nname = "meow-common"\s*\nversion = "([^"]+)"',
            lockfile.read_text(encoding="utf-8"),
        )
        if match:
            return match[1]
    raise RuntimeError("could not determine meow-rs version from meow-rs/Cargo.toml or libmeow/Cargo.lock")


def meow_commit(root: Path = ROOT) -> str:
    """Read the pinned meow-rs submodule commit from the repository gitlink."""
    for command, pattern in (
        (["git", "ls-files", "--stage", "--", "meow-rs"], r"160000 ([0-9a-f]{40}) 0\tmeow-rs"),
        (["git", "ls-tree", "HEAD", "--", "meow-rs"], r"160000 commit ([0-9a-f]{40})\tmeow-rs"),
    ):
        result = subprocess.run(command, cwd=root, capture_output=True, text=True, check=False)
        if result.returncode == 0:
            match = re.fullmatch(pattern, result.stdout.strip())
            if match:
                return match[1]
    raise RuntimeError("could not determine pinned meow-rs submodule commit")


def crumb(title):
    return f'<div class="crumb"><a href="index.html">文档首页</a><span>/</span>{title}</div>'


def article(slug, context=None):
    body = (HERE / f"partials/{slug}.html").read_text(encoding="utf-8")
    if context:
        body = Template(body).substitute(context)
    headings = Headings()
    headings.feed(body)
    toc = "".join(f'<a href="#{escape(key)}">{escape(label)}</a>' for key, label in headings.items)
    symbol, intro, _ = DOCS[slug]
    return f'''{crumb(NAV[slug])}
      <header class="page-title {slug}"><span class="tile-icon">{icon(symbol)}</span>
      <h1>{NAV[slug]}</h1><p>{intro}</p></header>
      <div class="doc-layout"><article class="article">{body}</article>
      <aside class="toc"><nav aria-label="本页目录"><strong>本页目录</strong>{toc}</nav></aside></div>'''


def build(out: Path = OUT) -> Path:
    if out.exists():
        rmtree(out)
    out.mkdir(parents=True)
    copytree(HERE / "static", out / "static")
    (out / "assets").mkdir()
    for group in SHOTS.values():
        for slug, _, _ in group:
            copy2(ROOT / "assets" / f"{slug}.png", out / "assets")
    copy2(ROOT / "sample-profile.yaml", out)
    copytree(ROOT / "docs" / "examples", out / "examples")
    layout = Template((HERE / "layout.html").read_text(encoding="utf-8"))
    version = escape((ROOT / "VERSION").read_text(encoding="utf-8").strip())
    meow_context = {
        "meow_commit": escape(meow_commit()),
        "meow_version": escape(meow_version()),
    }
    for slug, title in NAV.items():
        nav = []
        for key, label in NAV.items():
            current = ' aria-current="page"' if slug == key else ""
            short_label = {"index": "首页", "gallery": "截图"}.get(key)
            if short_label:
                label = f'<span class="full-label">{label}</span><span class="short-label">{short_label}</span>'
            nav.append(f'<a href="{key}.html"{current}>{label}</a>')
        if slug == "index":
            content = home()
        elif slug == "gallery":
            content = gallery()
        else:
            content = article(slug, meow_context if slug == "meow" else None)
        page = layout.substitute(title=title, version=version, description=f"ProxyCat {title} · iOS 与 macOS 原生 meow-rs 客户端",
                                 content=content, navigation="".join(nav), github=icon("github"), external=icon("external"))
        (out / f"{slug}.html").write_text(page)
    return out


def main():
    out = build(OUT)
    print(f"Built {len(NAV)} pages in {out}")


if __name__ == "__main__":
    main()
