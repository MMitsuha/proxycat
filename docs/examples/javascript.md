# ProxyCat 原生 JavaScript 示例

想先确认脚本能运行，可以从「手动回显」开始，只需连接 VPN。要观察请求到达源站时和响应回到客户端时的区别，可以运行下方的回显服务。两份 YAML 均带完整函数和示例输入，可分别使用。[四条请求与响应规则](js-rewrite.yaml) · [五个脚本任务](js-jobs.yaml)

## 加入测试配置

1. 在测试配置的 YAML 中启用 `mitm.enable`。已有 `mitm` 段时，把所需规则追加到 `mitm.rules`、任务追加到 `mitm.jobs`，沿用现有列表和缩进。请求和响应各采用第一条匹配规则，测试规则应放在会匹配同一路径的通用规则之前。
2. 对于 HTTP 改写示例，测试配置的 `mitm.ports` 需包含 `8080`。如果配置已经限定 `mitm.domain`，将测试源站加入域名列表。两份示例均使用 `echo.example.test`。请让测试客户端及 ProxyCat 所在设备能将它解析到自己的源站，或把 YAML 和下面命令中的主机名换成自己的测试主机名。规则的 `url` 是正则表达式，其中的域名分隔点写成 `\.`。
3. 保存并启用测试配置，连接 VPN；已连接时重新加载配置。在 **设置 → 脚本任务** 可以看到已启用的任务。只有下文的「联网回显」和「HTTP 改写」需要运行回显服务。

在同一台 Mac 上运行代理和回显服务时，可在测试配置顶层的 `hosts` 中添加以下映射，再使用下方显式经过代理的 curl 命令。用 iPhone 访问电脑上的源站时，把地址换成电脑的局域网 IP。

```yaml
hosts:
  echo.example.test: 127.0.0.1
```

## 在设置里运行任务

选择下表中的任务，在输入框填入示例文本，再点「运行脚本」。任务通过 `run(event, done)` 接收输入，直接返回字符串或调用一次 `done(text)` 就能在页面看到结果。[任务源码](js-jobs.yaml)

| 任务 | 怎么试 | 应看到的结果 |
|---|---|---|
| 手动回显 | 输入 `你好`。脚本读取 `event.input` 并直接返回。 | `收到：你好` |
| 本地便签 | 依次输入 `写入 下午三点`、`读取`、`清除`、`读取`，每次各运行一次。 | 依次为 `已保存：下午三点`、`下午三点`、`已清除`、`尚无便签`。对应 `storage.setItem`、`getItem` 和 `removeItem`。保留相同脚本源码，重连后仍可读回已保存的值。 |
| 定时记录 | 首次启用后，保持 VPN 运行，跨过一个整分钟，再手动运行。 | 五字段 `cron: "* * * * *"` 以设备本地时间触发。脚本在 `event.trigger === "cron"` 时保存时间，在手动运行时显示 `上次定时运行（UTC）：…`。首次触发前显示 `等待首次定时运行`。 |
| 测试通知 | 在任务页允许系统通知，输入 `开会`，运行。 | 任务页显示 `通知已入队` 或 `通知未入队`。投递后通知标题是「ProxyCat 测试通知」，正文是「开会」。横幅展示由系统通知设置控制。 |
| 联网回显 | 启动下面的源站，输入 `你好`。脚本通过 `proxycat.http` 向 `/echo` POST 一段文本，在回调中调用 `done`。 | 正常返回 `HTTP 200 · 你好`；将脚本中的路径改成 `/missing`，返回 `服务器返回 HTTP 404`。同一源站无法连接时走 `error` 分支。 |

`network-hosts` 只填目标主机名或 IP，端口写在请求 URL 中。联网回调接收 `(error, response)`，成功取得 HTTP 响应时可读 `response.status`、`headers` 和文本 `body`。在回调里提交结果的脚本，入口函数直接结束，让运行时执行已排队的请求。

## 启动回显服务

在运行 ProxyCat 的 Mac 上，可从仓库根目录运行下列命令。默认只监听回环地址；用 iPhone 测试时，在同一局域网的电脑上通过 `--bind` 指定那台电脑的局域网 IP，并让测试域名解析到该地址。服务仅需 Python 3.8 或更新版本。所有示例使用明文 HTTP。[回显服务源码](js-echo.py)

```sh
python3 docs/examples/js-echo.py
```

## 从客户端验证 HTTP 改写

下面的 curl 命令在运行 ProxyCat 的 Mac 上执行，并假定当前配置启用了本机混合代理端口 `7890`。如果端口不同，替换 `proxy` 变量。测试 iPhone 时，让该设备上的 HTTP 测试客户端经过 ProxyCat 发出相同的请求。

```sh
proxy=http://127.0.0.1:7890
origin=http://echo.example.test:8080
```

### 请求文本、方法、路径与头部

```sh
curl --noproxy '' -x "$proxy" -si -H 'Content-Type: application/json' \
  --data '{"title":"hello"}' "$origin/draft"
```

`request-js` 解析 `request.body`、添加 JSON 字段，并把 `POST /draft` 改成 `PUT /saved`。源站的回显响应应包含 `X-Origin-Route: PUT /saved`、`X-Origin-Stage: saved` 和正文 `{"title":"hello","saved":true}`。[请求规则](js-rewrite.yaml)

### 响应文本、状态码与请求上下文

```sh
curl --noproxy '' -x "$proxy" -si -H 'X-Theme: dark' "$origin/preview"
```

源站返回 `200` 与 `{"title":"hello"}`。`response-js` 从 `response.request.headers` 读取请求中的主题，并修改 `response.status`、`headers` 和 `body`。客户端应收到 `201`、`X-Preview: ready` 和 `{"title":"hello","theme":"dark"}`。去掉 `X-Theme` 后，主题为 `light`。[响应规则](js-rewrite.yaml)

### 二进制上传、下载与完成回调

```sh
printf '\101\377\000' | curl --noproxy '' -x "$proxy" -sS -D /dev/stderr \
  -H 'Content-Type: application/octet-stream' --data-binary @- "$origin/bytes" | od -An -tx1
```

| 观察点 | 字节（十六进制） | 脚本行为 |
|---|---|---|
| 客户端上传 | `41 ff 00` | `request.body` 中，首字符是 A，非法 UTF-8 字节显示为替换字符，末尾为 NUL。`request.bodyBytes` 保留三个原始字节。 |
| 源站接收并回显 | `42 ff 00` | `request-js-binary` 原地修改首字节，调用 `done(request)`。响应头 `X-Origin-Bytes: 42 ff 00` 由源站生成。 |
| 客户端下载 | `e7 8c ab` | `response-js-binary` 读取回显的两种正文视图，将新的 `Uint8Array` 赋给 `response.bodyBytes`。终端最后一行是「猫」的 UTF-8 字节。 |

请求和响应的 `body` 与 `bodyBytes` 都从各自阶段的输入生成。改文本时写 `body`，改字节时写 `bodyBytes`。同时修改两者时，结果必须表示同一组字节。示例让内核按结果更新 `Content-Length`。[双向二进制规则](js-rewrite.yaml)
