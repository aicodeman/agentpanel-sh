# AgentPanel.sh

> **项目主页**：[aicodeman.github.io/agentpanel-sh](https://aicodeman.github.io/agentpanel-sh/) — 黑白道家主题 · 以无为之道，守一机之常

**一个 `.sh` 文件就是一个可独立运行的 7×24 服务器运维 Agent。**

纯 POSIX Shell、零第三方依赖、兼容麒麟 V10 自带 `/bin/sh` 与 Python 3.8 环境。无模型时以本地规则引擎零 Token 巡检；配置任意** OpenAI 兼容大模型**后即可对话问诊——不绑定任何厂商，云端 API、自建网关、本地 Ollama / vLLM / LM Studio 均可接入。

## 为什么做这个

传统面板（宝塔 / 小皮）功能齐全但核心闭源、常驻进程重；现代开源面板（1Panel / HestiaCP）好用但依赖 Go / Docker / 大量系统组件。如果你只想要一个**看得懂、能审计、拷过去就能跑**的轻量运维助手，单文件 Shell 是成本最低的形态。

设计上吸收了以下开源项目的成熟范式（均未复制其代码）：

| 参考项目 | 借鉴点 |
|---|---|
| [suoten/ServerGuard](https://github.com/suoten/ServerGuard) | 零依赖常驻巡检、登录失败/挖矿进程/磁盘阈值等安全信号 |
| [midoks/mdserver-web](https://github.com/midoks/mdserver-web) | 一条脚本完成安装、可审计的简洁性 |
| [EthanChan050430/Saki-Panel](https://github.com/EthanChan050430/Saki-Panel) | 风险分级、变更需人工审批、单次运行预算上限 |
| [1Panel-dev/1Panel](https://github.com/1Panel-dev/1Panel) | 默认安全入口、loopback 优先、最小权限 |

## 功能

- **只读巡检 `check`**：CPU、内存、磁盘、负载、关键服务、监听端口、24h SSH 失败次数、疑似挖矿进程、Let's Encrypt 证书到期。规则引擎本地判定，正常巡检 **Token 消耗为 0**。
- **统一模型接口 `model`**：所有模型走同一个 OpenAI 兼容 `/chat/completions` 端点，支持任意厂商与自建网关；13 个内置预设一键切换，也支持完全自定义（Base URL、模型名、鉴权头模板、附加请求头、本地免鉴权、单次计费估算）。
- **对话问诊 `ask`**：把只读指标作为上下文调用当前模型；未配置模型时由本地规则引擎回答常见问题。
- **变更审批 `propose` / `approve` / `deny`**：脚本自身**没有任何直接写系统的接口**，所有变更先生成审批单，人工放行才执行白名单动作（`restart-service`、`clean-logs`）。`/etc/shadow`、私钥、`rm -rf /`、`curl|sh` 等硬红线连审批都无法绕过。
- **预算熔断**：按日累计估算费用，达到 `AGENTPANEL_DAILY_BUDGET` 直接停止发请求。
- **全量审计 `audit`**：采集、对话、审批均写入 `audit.jsonl`，绝不记录 API Key。
- **常驻部署 `install` / `uninstall`**：安装为 systemd timer，每 30 分钟巡检一次，默认不启动、需人工启用。

## 远程一键安装

直接复制下面一行（固定版本 v1.1.0，带 SHA256 校验，下载后安装为 systemd timer，**默认不启动**）：

```sh
curl -fsSL https://github.com/aicodeman/agentpanel-sh/releases/download/v1.1.0/agentpanel.sh -o /tmp/agentpanel.sh && echo "f02ed9bb037b6dc40b099ebeac342bfd59b3e0e16a23c3140253561dfb3680be  /tmp/agentpanel.sh" | sha256sum -c - && sudo sh /tmp/agentpanel.sh install
```

仅下载脚本、暂不安装常驻服务：

```sh
curl -fsSL https://github.com/aicodeman/agentpanel-sh/releases/download/v1.1.0/agentpanel.sh -o agentpanel.sh && chmod +x agentpanel.sh && ./agentpanel.sh doctor
```

跟踪最新版本的 raw 直链（国内网络可能无法直连 `raw.githubusercontent.com`，此时请用上面的 Release 直链）：

```sh
curl -fsSL https://raw.githubusercontent.com/aicodeman/agentpanel-sh/main/agentpanel.sh -o agentpanel.sh && chmod +x agentpanel.sh
```

> 说明：`install` 依赖 `$0` 定位脚本自身并复制到 `/usr/local/bin/agentpanel.sh`，因此**不能**用 `curl ... | sh` 管道方式安装；请先下载到文件再执行。安装后按提示启用定时巡检：`sudo systemctl enable --now agentpanel-check.timer`。

## 快速开始

```sh
chmod +x agentpanel.sh
./agentpanel.sh check          # 立即巡检
./agentpanel.sh doctor         # 环境自检
./agentpanel.sh model list     # 查看内置模型预设
./agentpanel.sh ask "检查磁盘和负载"
```

## 接入任意大模型

### 方式一：内置预设一键切换

```sh
./agentpanel.sh model list                       # 列出 13 个预设
./agentpanel.sh model use openai                 # 腾讯混元 / DeepSeek / OpenAI / 通义 / 智谱 / Kimi / 豆包 / 硅基流动...
export AGENTPANEL_API_KEY=你的密钥
./agentpanel.sh model test                       # 实测连通性
```

本地模型（Ollama / LM Studio / vLLM）无需 Key，切换即用：

```sh
./agentpanel.sh model use ollama
./agentpanel.sh ask "内存和负载怎么样"
```

切换预设时可用 `--model` 覆盖默认模型名，例如 `./agentpanel.sh model use openai --model gpt-4o`。

### 方式二：完全自定义（任意 OpenAI 兼容接口）

```sh
# 自建网关 / 第三方兼容端点，密钥从环境变量读取（推荐）
./agentpanel.sh model set \
  --base https://gateway.example.com/v1 \
  --model my-favorite-model \
  --key-env MY_LLM_API_KEY \
  --auth-header 'Authorization: Bearer __KEY__' \
  --extra-headers 'X-Tenant: ops|HTTP-Referer: https://example.com' \
  --cost 0.02
./agentpanel.sh model test
```

`model set` 选项：

| 选项 | 说明 |
|---|---|
| `--base URL` | OpenAI 兼容 API 根地址，请求会拼 `/chat/completions` |
| `--model NAME` | 任意模型名 |
| `--key KEY` / `--key-env VAR` | 直接给密钥，或指定从哪个环境变量读密钥（推荐后者） |
| `--auth-header FMT` | 鉴权头模板，`__KEY__` 为密钥占位符；默认 `Authorization: Bearer __KEY__`，可改为 `x-api-key: __KEY__` 等 |
| `--extra-headers 'A: 1\|B: 2'` | 附加请求头，用 `\|` 分隔 |
| `--no-auth` | 本地免鉴权模式（Ollama / vLLM / LM Studio） |
| `--cost N` | 单次调用估算费用（元），用于日预算熔断；本地模型可设 `0` |

配置来源优先级（高 → 低）：**进程环境变量 > `$AGENTPANEL_DATA_DIR/model.env` > `/etc/agentpanel/env` > 内置默认**。切换结果保存在 600 权限的本地 `model.env`，`./agentpanel.sh model show` 可查看当前配置（密钥脱敏，仅显示长度）。

安装为 7×24 常驻巡检：

```sh
sudo ./agentpanel.sh install
sudo systemctl enable --now agentpanel-check.timer
```

## 命令一览

| 命令 | 说明 |
|---|---|
| `check [--quiet]` | 只读巡检；`--quiet` 仅异常时输出，适合定时任务 |
| `ask "<问题>"` | 对话问诊（配置了模型走大模型，否则本地规则） |
| `model list` | 列出内置模型预设（仅模板，支持任意自定义） |
| `model use <名称> [--model X]` | 切换预设，可覆盖模型名 |
| `model set --base U --model M ...` | 完全自定义模型接口 |
| `model show` / `model test` | 查看当前配置（密钥脱敏） / 实测连通性 |
| `doctor [--live]` | 环境自检；`--live` 实测模型连通性 |
| `propose <动作> <参数>` | 生成审批单，不执行 |
| `pending` / `approved` | 列出审批单 |
| `approve <ID>` / `deny <ID>` | 人工放行 / 拒绝 |
| `audit [行数]` | 查看审计日志 |
| `install` / `uninstall` | 安装 / 卸载 systemd 常驻巡检（需 root） |

审批动作示例：

```sh
./agentpanel.sh propose restart-service nginx
./agentpanel.sh pending
./agentpanel.sh approve AP-20261225081500-1234
```

## 安全设计

1. **默认只读**：采集全走 `/proc`、`df`、`ss`、`systemctl` 等只读接口，面板本身无直接写系统入口。
2. **审批与白名单**：只有人工放行的白名单动作才执行，服务名必须在 `AGENTPANEL_SERVICES` 内，日志清理限定在 `/var/log/` 或 `./log/`。
3. **硬红线不可绕过**：`rm -rf /`、`mkfs`、`dd if=`、`/etc/shadow`、SSH 私钥、`curl|sh` 等一律拒绝，连审批单都不会生成。
4. **凭据隔离**：密钥只从环境变量、`--key-env` 指定的变量、或 600 权限的本地环境文件读取；不打印、不写审计/计费日志、不进审批单。`model.env` 权限 600，数据目录 700，`.gitignore` 已排除 `*.env`。
5. **预算硬熔断**：调用前检查当日累计费用，超限直接拒绝请求并返回非零退出码。

## 与 SysAgent 的关系

本仓库是**完全独立的单文件项目**，不依赖任何其他仓库。若需要完整的 Function Calling 工具引擎、审批队列与可视化对话面板，可搭配 [sysagent](https://github.com/aicodeman/sysagent)；二者可独立使用，也可共存。

## 许可

MIT License — Copyright (c) 2026 aicodeman
