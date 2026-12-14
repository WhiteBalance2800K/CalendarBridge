<p align="center">
  <img src="Assets/AppIcon.png" width="96" height="96" alt="CalendarBridge Icon" style="border-radius: 22px;" />
</p>

# CalendarBridge

**中文** | [English](README.en.md)

用 iPhone 的苹果日历给家里的 Mac 派活，Mac 跑完 Codex 再把结果写回日历。

---

## 这是干啥的？

出门在外突然想让 AI 帮你调研个东西、写段脚本、整理份文档，但又不想搭服务器、不想搞内网穿透、也不想折腾 Telegram / 飞书机器人？

CalendarBridge 直接拿**苹果自带的日历 + iCloud 同步**当传话筒：

1. 你在 iPhone 日历里新建一条日程，标题写 `执行：帮我整理 xxx`（或者 `定时：...` 到点再跑）。
2. iCloud 自动把这条日程同步到你家里的 Mac。
3. Mac 后台常驻的 CalendarBridge 收到通知，自动调用本机的 **Codex CLI** 干活。
4. 干完之后，它把执行结果写回这条日程的备注里，标题改成完成日期（如 `2026--11--01 原标题`），你手机上刷新日历就能直接看到结果。

Mac 上还自带一个极简的原生任务看板（点菜单栏小信鸽图标打开），分「等待 / 进行 / 完成」三列，点开能看运行时间、所用模型和完整执行日志，也能一键跳转到 Codex 桌面端继续聊。

---

## 怎么安装和使用

### 安装

#### 准备条件

1. 一台 **macOS 14+** 的 Mac（平时开着机、连着网、保持登录状态）。
2. 已安装并登录好 **Codex CLI**（终端里能跑 `command -v codex`）。
3. 在 iPhone 或 Mac 的日历里，新建一个 **iCloud 账户下**的独立日历，默认命名为 **`AI 任务`**（不要建在“在我的 Mac 上”本地日历里）。

#### 方式一：直接下载安装包（推荐）

1. 去本仓库的 [Releases](../../releases) 页面下载最新的 `CalendarBridge-vX.X.X-arm64.dmg`。
2. 打开 `.dmg`，把 `CalendarBridge.app` 拖到你的 `~/Applications`（或 `/Applications`）目录。
   > 注：安装包为本地 ad-hoc 签名，首次打开如提示“无法验证开发者”，可执行 `xattr -dr com.apple.quarantine ~/Applications/CalendarBridge.app` 后再打开。
3. 在终端里初始化配置、授权日历并预览：

```bash
APP="$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge"

# 1. 生成默认配置（位于 ~/Library/Application Support/CalendarBridge/config.json）
"$APP" init-config

# 2. 申请系统日历完整访问权限
"$APP" authorize

# 3. 查看已同步的日历，确认能看到你的 iCloud「AI 任务」日历
"$APP" calendars

# 4. 只读预览一次（不会真的跑 Codex，也不会改日历）
"$APP" once
```

4. 确认没问题后，手动前台启动测试（按 `Ctrl+C` 停止）：

```bash
"$APP" watch --execute
```

#### 方式二：从源码构建并注册后台常驻（launchd）

构建需要 Xcode（Swift 5.9+）：

```bash
git clone https://github.com/WhiteBalance2800K/CalendarBridge.git
cd CalendarBridge

# 运行全套测试 + 构建
bash scripts/verify.sh

# 安装到 ~/Applications/CalendarBridge.app 并生成配置（不会立刻启动）
bash scripts/install.sh

# 授权日历 & 检查日历 & 预览
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" authorize
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" calendars
"$HOME/Applications/CalendarBridge.app/Contents/MacOS/calendarbridge" once

# 确认无误后，正式启动后台常驻服务
bash scripts/start.sh
```

停掉后台服务（保留所有配置和历史记录）：

```bash
bash scripts/stop.sh
```

### 使用

#### 在手机日历里发任务

在你的 iCloud「AI 任务」日历里新建一条普通日程（**不要加参与人、不要设重复**）：

**例子 1：马上执行**

```text
标题：执行：用 Sol 写一个清理旧日志的脚本

备注：
帮我写一个 bash 脚本，清理某目录下 30 天前的 .log 文件，先支持 --dry-run 预览。
```

**例子 2：定时执行（关闭“全天”，选好开始时间）**

```text
标题：定时：总结本周工作要点

备注：
整理一下本周的任务进展，控制在 300 字以内。
模型：Astra
提交版本：1
```

#### 常用操作与小规则

- **指定模型**：标题或备注里直接写 `Astra`、`Sol`、`Terra`、`Luna`（大小写都行），不写则按内容关键词自动分流。
- **改期与撤回**：定时任务还没开跑前，直接在日历里拖动时间就能改期；删掉日程或去掉 `执行：` / `定时：` 前缀就自动撤回。
- **重新执行同一条日程**：跑完直接把标题改回 `执行：` 不会重跑；真想重跑请把备注里的 `提交版本：1` 改成 `提交版本：2`，最后把标题改回 `执行：...`。
- **反馈分隔线**：程序写回的内容都在 `--- CalendarBridge 自动反馈 ---` 分隔线下面，别把新要求写到分隔线后面。
- **扫描范围**：默认只扫描过去 30 天到未来 365 天内的日程。
- **打开 Mac 任务看板**：直接双击 `CalendarBridge.app`，或点击右上角菜单栏的小信鸽图标；关掉窗口不会停止后台服务。

---

## 怎么实现的 & 配置文件

### 怎么实现的？

整个项目是**纯原生 macOS App（Swift + SwiftUI + AppKit + EventKit + launchd）**，**零第三方依赖**，直接跑在 macOS 14+ 上。

#### 1. 整体链路

```text
iPhone 日历新建日程（执行：... / 定时：...）
  → iCloud 自动同步到 Mac
  → EventKit 发出 EKEventStoreChanged 通知（外加唤醒/解锁/恢复联网/15分钟低频补查兜底）
  → 防抖 2 秒后读取专用的 iCloud 日历
  → 先把任务记到本地账本（ledger.json），再把日历标题改成「执行中：」
  → 按规则挑好模型，启动 codex exec（带沙箱隔离）干活
  → 跑完先把结果落盘，再把结果摘要写回日历备注，标题改为完成日期
```

#### 2. 核心机制（大白话版）

- **不用死循环轮询**：平时靠 macOS 系统的 `EKEventStoreChanged` 事件通知触发，外加电脑唤醒、解锁、网络恢复时主动看一眼，再配一个默认每 15 分钟一次的只读安全补查防止漏通知。平时不干活时完全不调模型、不烧额度。
- **定时闹钟**：遇到 `定时：` 日程，会把开始时间记在本地账本里，并设一个系统一次性墙钟定时器，到点才启动，不靠高频轮询硬等。
- **自动选模型**：未指定模型时按关键词分流（复杂/架构/深入/证明 → `Astra`；代码/编程/脚本/调试/分析 → `Sol`；其他 → `Luna`）。每次路由会读一下本机 `~/.codex/models_cache.json`，自动挑该家族里版本号最新的可见模型；读不到就用配置文件里的默认映射。
- **防重复跑、防误覆盖**：
  - 每条任务用「日历外部同步 UID + 标题和正文 SHA-256」做唯一键，记在本地 `ledger.json` 里，并用独占文件锁保证单实例串行排队。
  - 跑到一半要是断电或程序被杀，下次启动会把上次未知状态的任务标成「等待确认」，**绝不自动重跑**，避免重复操作或白烧额度。
  - 干活期间如果你在手机上改了日程正文，写回前会比对本地快照，发现变了就不覆盖你的修改，结果保留在本地。
- **沙箱与进程清理**：
  - Codex 默认在独立工作目录里以 `workspace-write`（或 `read-only`）沙箱模式跑，不提供关闭沙箱的选项；想写其他目录必须在配置 `writableDirectories` 里手动放行，且禁止包含状态目录。
  - 子进程通过只读存活管道盯着父进程：就算主程序被 `kill -9` 强杀，子进程组也会立刻跟着停掉，不留孤儿进程。
- **自动起简称 & 联动 Codex 桌面端**：
  - 执行开始时，同一个 Codex 会话会顺手先吐一句 8～12 字的中文任务简称，看板实时更新（不另开模型，也不改日历原标题）。
  - 在配置里打开 `"codexGUI": true` 后，会记录真实的 Codex 会话 ID，在看板详情里点「在 Codex 中打开」直接通过 `codex://threads/<id>` 跳过去接着聊。
- **纯只读的原生看板**：
  - 看板只读本地账本和日志文件，不碰日历、不抢锁；侧滑详情用 AppKit Core Animation 驱动，日志用原生 `NSTextView`（TextKit 2）增量渲染，打开大日志也不卡。

### 配置文件在哪？

配置文件在 `~/Library/Application Support/CalendarBridge/config.json`（也可在看板右上角点齿轮图标直接定位），示例见 [`config/config.example.json`](config/config.example.json)：

| 字段 | 说明 |
| --- | --- |
| `calendarName` | 要监听的 iCloud 日历名称，默认 `AI 任务`（忽略空格和大小写） |
| `calendarIdentifier` | 如果有重名日历，填入 `calendars` 命令查到的唯一 ID |
| `codexPath` | `codex` 可执行文件的绝对路径 |
| `workspace` | Codex 干活的默认工作目录 |
| `stateDirectory` | 账本、锁和每次运行的日志存放目录（必须和 `workspace` 相互独立） |
| `models` | `astra / sol / terra / luna` 对应的默认模型；设为 `{}` 则直接用 Codex 默认模型 |
| `modelCatalogPath` | 本机 Codex 模型缓存路径（如 `~/.codex/models_cache.json`），用于自动选同家族最新版 |
| `sandbox` | 沙箱模式：`workspace-write` 或 `read-only` |
| `writableDirectories` | 额外允许 Codex 写入的目录列表（绝对路径） |
| `reconciliationSeconds` | 安全补查间隔（秒），默认 `900`（15 分钟） |
| `codexGUI` | 设为 `true` 时记录会话 ID，支持在看板里一键「在 Codex 中打开」 |

改完配置后记得重启一下服务（`bash scripts/stop.sh && bash scripts/start.sh`）。

### 注意事项与局限

- **iCloud 同步延迟**：苹果 iCloud 日历的推送速度不由本程序控制，通常几秒到几十秒。
- **Mac 必须醒着且联网**：电脑合盖休眠或关机时没法跑任务，醒来并联网后会自动补查补执行。
- **单台 Mac 运行**：本地文件锁只能防止同一台 Mac 重复接单，不要同时在两台 Mac 上监听同一个任务日历。
- **状态和日志目录含私人记录**：`~/Library/Application Support/CalendarBridge/` 里存着你的任务内容和执行日志，不要公开整个目录。
