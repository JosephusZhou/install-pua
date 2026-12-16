<div align="center">

# pua 技能安装器

**一条命令，把 [pua](https://github.com/tanweai/pua) 技能装到 13 款 AI 编程 Agent 上**

装 / 升级 / 卸载 / 查状态全都有，装之前可以先预览要改哪些文件

[![License: MIT](https://img.shields.io/badge/License-MIT-green.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-macOS%20%7C%20Linux%20%7C%20Windows-blue.svg)](#快速开始)
[![Bash](https://img.shields.io/badge/bash-3.2%2B-4EAA25.svg)](#快速开始)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE.svg)](#快速开始)
[![Agents](https://img.shields.io/badge/agents-13-orange.svg)](#支持的-agent)

[快速开始](#快速开始) · [支持的 Agent](#支持的-agent) · [命令与参数](#命令与参数) · [工作原理](#工作原理) · [常见问题](#常见问题) · [开源协议](#开源协议)

</div>

---

## 这是什么

[pua](https://github.com/tanweai/pua) 是一个给 AI 编程助手用的技能包，用大厂 PUA 话术和结构化排查方法逼着 AI 把活干完，不许摆烂。

问题是：每家 Agent 找技能的目录都不一样，有的读公共目录、有的读自己的私有目录、有的干脆只认插件。手工复制一圈下来，升级时还得再手工复制一遍。

这个仓库就是干这件事的安装器：**一份技能真源 + 按每家 Agent 的规矩分发**，顺便把升级、卸载和历史残留清理也一起解决了。

- 只维护一份真源，其余位置该软链的软链、该装插件的装插件，不复制一堆副本
- 只写真正需要写文件的那几家，剩下 10 家读公共目录就完事，一个字节都不多写
- 清理只删自己建的东西，删之前先算清楚，`--dry-run` 可以先看计划再决定

## 快速开始

### macOS / Linux

```bash
git clone https://github.com/JosephusZhou/install-pua.git
cd install-pua
bash install-pua.sh
```

不想克隆也可以直接跑：

```bash
curl -fsSL https://raw.githubusercontent.com/JosephusZhou/install-pua/main/install-pua.sh | bash
```

### Windows

```powershell
Invoke-WebRequest -UseBasicParsing `
  https://raw.githubusercontent.com/JosephusZhou/install-pua/main/install-pua.ps1 `
  -OutFile install-pua.ps1

powershell -ExecutionPolicy Bypass -File .\install-pua.ps1
```

### 跑起来会看到

```
pua 技能安装器  ·  共享目录 /Users/you/.agents/skills
──────────────────────────────────────────────
  1) 安装 / 补装
  2) 升级（从 GitHub 拉最新）
  3) 卸载
  4) 查看状态
  0) 退出
```

选完数字之后是勾选界面：`↑↓` 移动、`空格` 勾选、`a` 全选、`回车` 确认、`q` 放弃。

> 装完重启对应的 Agent 才会生效。Claude Code 里用 `/pua:pua`、`/pua:p9` 这类命令；其它 Agent 用 `$pua`、`$pua-on`、`$pua-p9` 这类技能名。

## 支持的 Agent

共 13 款。默认只认 **PATH 里的可执行文件** 和 **已安装的应用程序**，光有配置目录不算装过（配置目录常常是卸载残留，或者本安装器自己写文件时建出来的）。

| Agent | 检测依据 | 接入形态 | 会写的文件 |
| --- | --- | --- | --- |
| Claude Code | `claude` CLI | plugin `pua@pua-skills` | 无技能文件，交给 plugin |
| Codex | `codex` CLI | 直读公共目录 | `~/.codex/prompts/pua.md` |
| opencode | `opencode` CLI | 直读公共目录 | `~/.config/opencode/command/pua.md` |
| pi | `pi` CLI | 直读公共目录 | `~/.pi/agent/extensions/pua` |
| OMP (Oh My Pi) | `omp` CLI | 直读公共目录 | `~/.omp/agent/extensions/pua` |
| MiniMax Code | `mcode` / `mcode-tools` | 直读公共目录 | 不写 |
| Trae CN | `trae` CLI 或 `Trae CN.app` | 直读公共目录 | 不写 |
| Trae | `Trae.app` | 直读公共目录 | 不写 |
| Antigravity CLI | `agy` CLI 或 `Antigravity.app` | 直读公共目录 | 不写 |
| Qoder CN | `qoder` CLI 或 `Qoder CN.app` | 直读公共目录 | 不写 |
| Qoder | `Qoder.app` | 直读公共目录 | 不写 |
| WorkBuddy | `workbuddy` CLI 或 `WorkBuddy.app` | 私有技能目录软链 | `~/.workbuddy/skills/pua*` |
| WorkBuddy AI | `WorkBuddy AI.app` | 私有技能目录软链 | `~/.workbuddy-ai/skills/pua*` |

两个细节：

- **Claude Code 只认 `claude` CLI**，只装了 `Claude.app` 不算。缺 CLI 时会告警并跳过，不会写半截文件。
- **直读公共目录的 10 家里有 6 家完全不用写文件**，所以它们在勾选界面里是灰色的、勾不上——没东西可装。

## 命令与参数

### 动作

| 动作 | 说明 |
| --- | --- |
| `install` | 安装 / 补装。先同步真源、清理历史残留，再给选中的 Agent 落盘 |
| `upgrade` | 从 GitHub 拉最新源码后刷新所有**已经装过**的 Agent，不给没装过的 Agent 新建文件 |
| `uninstall` | 卸载。可选卸一部分或全部，只在全部卸载时才允许彻底清理 |
| `status` | 只读查看：真源在哪、共享目录里有几个技能、每家 Agent 什么状态 |

不带动作参数就是交互菜单。

### 参数

| `install-pua.sh` | `install-pua.ps1` | 作用 |
| --- | --- | --- |
| `--agents=codex,pi` | `-Agents codex,pi` | 指定 Agent。支持 `all`、`detected`（只处理检测到的）或逗号列表 |
| `--yes` / `-y` | `-Yes` | 全部用默认值，一个问题都不问 |
| `--force` / `-f` | `-Force` | 已经装过的也重装一遍 |
| `--purge` | `-Purge` | 卸载时连公共目录里的 `pua*` 和本地源码一起删（只在全量卸载时生效） |
| `--dry-run` | `-DryRun` | 只打印将要执行的每一条改动，一个字节都不落盘 |
| `--source=<dir>` | `-Source <dir>` | 直接用本地 pua 仓库，跳过下载 |
| — | `-Archive <url>` | 换分发包地址（Windows 版；等价于 Shell 版的 `PUA_ARCHIVE`） |

### 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `PUA_SRC` | `~/.local/share/pua-src/pua-main` | 本地源码目录 |
| `PUA_SHARED` | `~/.agents/skills` | 公共全局技能目录 |
| `PUA_ARCHIVE` | GitHub `main` 分支分发包 | 下载源码用的 tarball 地址（网络不通时换镜像） |

### 常用例子

```bash
# 先看看升级会动哪些文件，什么都不改
bash install-pua.sh upgrade --dry-run

# 只给 Codex 和 pi 装，全程不问
bash install-pua.sh install --agents=codex,pi --yes

# 看现在到底什么情况
bash install-pua.sh status

# 全量卸载，连真源和本地源码一起删干净
bash install-pua.sh uninstall --yes --purge
```

## 工作原理

### 一份真源

所有技能真源统一放在公共全局技能目录：

```
~/.agents/skills/pua/         ← 技能本体
~/.agents/skills/pua-on/
~/.agents/skills/pua-p9/
...
```

同步是**逐文件比对**的：内容不一样才写，写的时候顺手删掉技能目录内部已经不属于当前源码的多余文件。技能清单只从源码里枚举，**不会**对目标目录做 `pua*` 前缀匹配，所以你自建的 `pua-mine` 之类目录不会被读、不会被改、也不会被删。

### 三类接入方式

1. **直读公共目录**（10 家）：这类 Agent 自己就会扫 `~/.agents/skills`，所以不写任何技能文件。其中有 4 家还要额外一个入口文件或扩展（见上面的表）。
2. **私有技能目录 + 软链**（WorkBuddy、WorkBuddy AI）：每家私有目录里建一个指向真源的软链。Windows 上建不了目录软链时自动退回免提权的目录联接。
3. **插件**（Claude Code）：走 `claude plugin marketplace add` + `claude plugin install pua@pua-skills`，技能文件根本不落地。

### 清理是有判据的

历史版本的安装器往各家私有目录里写过软链，现在不这么干了，所以每次安装 / 升级都会扫一遍历史目录。但**只删满足全部条件的条目**：位置对、是软链、并且指向公共目录里的同名技能真源。

碰到同名但是真实目录、或者软链指向别处，一律保留并给你一条告警——宁可少删，不误伤。

### 安全设计

- `--dry-run` 下所有落盘操作都走同一套「计划」分支，只打印不执行，连 `mkdir` 都不做
- 卸载只移除自己建立的产物，认不出来的条目保留 + 告警
- `--purge` 只在全量卸载时生效；只卸一部分时会被忽略并告警，否则剩下的 Agent 会显示「已接入」但实际已经断链
- 检测到但没装的、没检测到但有残留的，都不会被自动处理，只会告警

### 状态怎么看

`status` 里每家 Agent 有四种状态：

| 状态 | 含义 |
| --- | --- |
| 已接入 | 工具检测到，pua 资产也全部就位 |
| 未安装 | 工具检测到了，但 pua 资产没到位 |
| 未检测到 | 工具没装，也没有残留 |
| 未检测到 · 有残留 | 工具没装，但留着以前装的 pua 资产。只告警，不自动删 |

### 文件都落在哪

| 路径 | 内容 |
| --- | --- |
| `~/.agents/skills/pua*` | 技能真源 |
| `~/.local/share/pua-src/pua-main` | 下载的 pua 源码 |
| `~/.local/state/pua/state.env` | 安装状态记录（全量卸载时删除） |

Windows 上对应 `%USERPROFILE%\.agents\skills`、`%USERPROFILE%\.local\...` 等。

## 常见问题

**装完不生效？** 重启对应的 Agent。技能和扩展都是在启动时扫描加载的，热加载不保证。

**提示下载失败？** 安装器默认从 GitHub 拉源码。网络不通时，先手动克隆 [pua](https://github.com/tanweai/pua)，再用 `--source=<pua 仓库路径>` 指过去，全程离线；或者用 `PUA_ARCHIVE` / `-Archive` 换个镜像地址。

**勾选界面里为什么有几家是灰的？** 那几家直读公共目录、不需要任何安装文件，没有可勾选项。真源同步会一并照顾到它们。

**`Trae` 和 `Trae CN` 被识别成一款了吗？** 没有，是两行独立记录，检测依据不同，可以分别装。

**升级会不会给没装的 Agent 偷偷建文件？** 不会。升级只刷新已经有 pua 资产的 Agent；没检测到又没资产的直接跳过并告警。

**卸载后我的其它技能还在吗？** 在。卸载只处理技能清单里的 `pua*`，公共目录里其它内容不动；`--purge` 也只删清单内的名字。

**支持 `busybox` / 老系统吗？** Shell 版要求 `bash 3.2+`（macOS 自带的就够），不依赖 `bash 4` 的特性。Windows 版要求 PowerShell 5.1+。

## 开源协议

本项目采用 [MIT 协议](LICENSE)，随便用、随便改、随便商用，保留版权声明即可。

---

### 关于 pua 技能

本项目只是安装器，技能内容本身来自 **[tanweai/pua](https://github.com/tanweai/pua)**：

> https://github.com/tanweai/pua

用法、技能清单、触发条件和更新日志都请看那个仓库。喜欢的话去给个 star。
