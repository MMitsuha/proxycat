# ProxyCat 文档站

## 本地预览

在仓库根目录运行以下命令，然后打开 [本地预览](http://127.0.0.1:8000/)。

```sh
python3 site/build.py
python3 -m http.server 8000 --bind 127.0.0.1 --directory build/pages
```

修改内容后，重新运行构建命令并刷新页面。

## 发布到 GitHub Pages

首次发布时，在仓库的 **Settings → Pages → Build and deployment → Source** 选择 **GitHub Actions**。

推送到 `main` 的改动如果涉及 `site/`、`docs/examples/`、`assets/*.png`、`VERSION`、`sample-profile.yaml` 或 Pages 工作流，就会自动构建并发布。也可在 **Actions → Deploy site to GitHub Pages → Run workflow** 选择 `main` 手动发布。

部署成功后，工作流的 `github-pages` 环境会显示站点链接。[GitHub Pages 自定义工作流文档](https://docs.github.com/en/pages/getting-started-with-github-pages/using-custom-workflows-with-github-pages)
