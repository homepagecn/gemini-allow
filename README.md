# gemini-allow

macOS 后台守护进程与 SwiftBar 插件，用于自动确认与批准 Google Gemini.app 中的执行权限弹窗（支持多会话自动跳转与免重复授权自签名）。

---

## 痛点与背景

在 macOS 原生 Google Gemini 应用（`com.google.GeminiMacOS`）中执行自动化任务或代码编写时，涉及本地文件读写、网络连接或终端命令等操作都会触发「允许」权限确认卡片。

若长时间运行复杂任务，用户必须守在屏幕前频繁手动点击。不仅如此：
1. **误点风险**：Gemini 会话正文的 Markdown 段落被 AppKit 渲染为 `AXButton`。若仅按包含「允许」文本进行匹配，会导致把正文中的"允许"当成按钮点掉，误将文本发入新会话，而真正的确认卡片却未被批准。
2. **多会话待办**：后台会话遇到权限确认时会出现红色旗帜标记，常规前台监控无法处理后台未激活会话。
3. **macOS 辅助功能授权**：临时签名的程序在重新编译后可能需要重新授权。支持按 App 授权的系统还会分别检查 Gemini 主程序和 Mini Chat 的访问权限。

`gemini-allow` 针对上述痛点提供了完整的自动化解决方案。

---

## 核心特性

- 🎯 **按钮识别**：在本机权限卡上优先点击“在此对话中允许”，同一张卡片不会再点“允许一次”或“始终允许”。新版卡片需要匹配按钮标识和同组的否定按钮。全自动模式还支持“取消 / 允许”卡片。服务不会审核命令内容。
- 💻 **仅限本机任务保护**：自动获取当前 Mac 系统名称（`SCDynamicStoreCopyComputerName`），并识别会话顶栏远程设备徽章、任务栏设备状态、输入栏设备芯片及远程设备断连横幅。遇到非当前电脑的任务时拒绝点击「允许」并缓存屏蔽该带旗会话，防止多设备同账号下跨机误点导致任务出错。
- 🚩 **多会话自动跳转与无缝回退**：扫描 UI 树中带有「需要注意」标记的红色旗帜会话，优先处理当前会话；当前会话无待办时自动跳转至带旗会话处理（批准本机任务、跳过非本机任务或冷却无按钮异常），随后自动切回跳转前正在浏览的原会话。
- 🔕 **侧栏切换验证**：通过 macOS 辅助功能点击会话按钮。若未切换，重新定位后重试一次，必要时用 `AXSelectedRows` 选择对应行。每次都核对会话按钮的选中状态。全程不移动鼠标或模拟键盘输入。
- 🛡️ **持久化代码签名**：使用本地登录钥匙串中的专属证书和固定标识符，让重新编译的程序保持相同的签名要求。实际访问范围由系统设置决定。
- 📊 **SwiftBar 菜单栏插件**：实时显示监控状态（运行/暂停/离线）与今日自动点击次数，支持菜单一键暂停、恢复、重启服务与快速查阅日志。
- ⚙️ **外部配置解耦**：匹配规则、本机限制开关、会话重试间隔、心跳频率等均保存在 `~/.gemini-allow.conf`，重启服务即可生效，无需重新编译。

---

## 目录结构

```text
gemini-allow/
├── config/
│   └── gemini-allow.conf.example    # 配置文件模板 (~/.gemini-allow.conf)
├── launchagent/
│   └── local.gemini-allow.plist.template # LaunchAgent 描述模板
├── scripts/
│   ├── build.sh                     # 编译并签名 Swift 源码
│   ├── install.sh                   # 一键安装部署服务与插件
│   ├── restart.sh                   # 更新源码后编译并重启，支持跳过编译
│   ├── setup-cert.sh                # 本地持久化自签名证书初始化
│   ├── switch-to-gemini-allow.sh    # 停用 GeminiAutoConsent 并启动本服务
│   ├── test.sh                      # 运行离线回归测试
│   └── uninstall.sh                 # 一键卸载清理
├── sources/
│   └── gemini-allow.swift           # 核心守护进程源码
├── tests/
│   ├── SessionTests.swift           # 模拟设备、侧栏和审批卡片
│   ├── restart-service.sh           # 隔离测试手动重启流程
│   └── switch-service.sh            # 隔离测试服务切换流程
└── swiftbar/
    └── gemini-allow.5s.sh           # SwiftBar 菜单栏状态监控插件
```

---

## 快速安装

> **默认授权范围**　服务会对本机会话的远程联网请求自动点击“在此对话中允许”。Gemini 可以使用来自本机的对话信息访问网络，并在远程电脑上保存文件和代码。服务跳过绑定其他 Mac 的会话。若希望手动确认远程联网请求，请在 `~/.gemini-allow.conf` 中将 `AUTO_APPROVE_ALL` 和 `ALLOW_CHAT_REMOTE_NETWORK` 都设为 `0`。

### 1. 克隆仓库
```bash
git clone https://github.com/homepagecn/gemini-allow.git
cd gemini-allow
```

### 2. 安装或切换服务

**从 GeminiAutoConsent 切换**时，在当前 Mac 的桌面用户下执行以下命令，无需 `sudo`。

```bash
./scripts/switch-to-gemini-allow.sh
```

脚本会停用 GeminiAutoConsent 的登录自启，停止当前用户的旧进程，保留原程序、规则和日志。确认旧服务退出后，脚本会启用并启动 `gemini-allow`，清除 `~/.gemini-allow.STOP`，最后用 `--probe` 检查辅助功能授权。重复执行会保留正在运行的进程。若二进制或 LaunchAgent 配置缺失，脚本会调用下方安装脚本。首次使用若提示探测失败，请完成第 3 步后重新执行切换脚本。

**仅安装本服务**时执行以下命令。它不会停用其他自动确认工具。

```bash
./scripts/install.sh
```

脚本将自动完成：
1. 生成专属代码签名证书并导入钥匙串。
2. 编译并使用固定标识符签名 `gemini-allow` 二进制至 `~/.local/bin/gemini-allow`。
3. 初始化配置文件 `~/.gemini-allow.conf`。
4. 注册并启动 LaunchAgent 守护进程（开机自启、奔溃自动拉起）。
5. 自动检测并挂载 SwiftBar 菜单栏插件。

### 3. 授予系统辅助功能权限
安装脚本会打开系统权限面板。

1. 在「系统设置 → 隐私与安全 → 系统与 App 保护覆盖」中打开 **`gemini-allow`** 的详细信息。使用主窗口时，只需将它对 **Gemini** 的访问设为「始终」。若系统显示「辅助功能」列表和开关，开启 `gemini-allow` 即可。
2. 若列表中未显示，点击下方 **`+`** 按钮，按 `Shift + Command + G` 输入以下路径，添加后按上一步授权。
   ```text
   ~/.local/bin/gemini-allow
   ```
3. 保持 Gemini 窗口打开，查看后台日志。即使 Mini Chat 未授权，主窗口仍应持续运行并输出 `HEARTBEAT`。

---

## 常用操作与配置

### 更新后手动重启

更新源码后，在仓库根目录执行以下命令，无需 `sudo`。

```bash
./scripts/restart.sh
```

脚本会编译并签名当前源码，替换 `~/.local/bin/gemini-allow`，然后重启当前用户的服务并显示新进程的 PID。编译或签名失败时，原进程继续运行。脚本保留已有配置和暂停状态，不会启动或停用 GeminiAutoConsent。

如果只修改了 `~/.gemini-allow.conf`，可以跳过编译，直接重启已安装的程序。

```bash
./scripts/restart.sh --no-build
```

### 状态控制
- **暂停监控**：
  ```bash
  touch ~/.gemini-allow.STOP
  ```
- **恢复监控**：
  ```bash
  rm -f ~/.gemini-allow.STOP
  ```
- **查看实时日志**：
  ```bash
  tail -f ~/Library/Logs/gemini-allow.log
  ```

### 全自动处理本机的授权卡片

在 `~/.gemini-allow.conf` 设置以下两项并重启服务。默认关闭全自动模式。

```ini
AUTO_APPROVE_ALL=1
ONLY_CURRENT_COMPUTER=1
```

**启用后会立即处理已有和后续授权请求**，包括“取消 / 允许”类文件夹访问，以及使用可联网的远程电脑执行任务。Gemini 可能获得整个目录的访问权，包括其中的私钥等敏感文件，也可能在远端保存代码和文件。服务不会逐项核对命令或路径。

新版卡片按“在此对话中允许”“允许一次”“允许”的顺序选择一个按钮。程序核对按钮标识及同组的“拒绝”“不允许”或“取消”，不会选择“始终允许”。“继续”仍需同组“拒绝”。全自动模式使用内置动作，不受旧版 `ALLOW_NEEDLE` 缺少对话授权的影响，同时优先于 `ALLOW_CHAT_REMOTE_NETWORK`。设备归属检查仍然生效。服务仅操作 Gemini 窗口，不代填密码或处理系统授权框。

重启后可在后台日志的 `START` 行核对 `autoApproveAll=true` 和 `onlyCurrent=true`。改回 `AUTO_APPROVE_ALL=0` 并重启可恢复原有规则，已授予的权限需在对应应用中撤销。

### 有红旗却没有自动确认，怎么排查？

红旗只表示会话需要注意，也可能是用量限额或等待输入。先核对后台进程、暂停标记和最近的心跳，再查看当前窗口和处理记录。

```bash
launchctl print "gui/$(id -u)/local.gemini-allow" | grep -E 'state =|pid ='
test -e ~/.gemini-allow.STOP && echo '已暂停'
grep -E ' (START|WAIT|HEARTBEAT|SKIP\[|PRESS\[)' ~/Library/Logs/gemini-allow.stdout.log | tail -12
~/.local/bin/gemini-allow --probe
grep -E 'START|WAIT |PAUSED|RESUME|FLAG 跳转|AXPress|AXSelectedRows|已核实|SKIP\[|MISS |CLEAR |PRESS\[|BACK\[' ~/Library/Logs/gemini-allow.log | tail -30
```

`--probe` 会列出侧栏可见的红旗，但不会打开后台会话、点击按钮或暂停守护进程。探测结果中的设备和按钮属于各窗口当前打开的会话。手动探测可能使用启动它的应用的权限。核对后台授权时，请看 `gemini-allow.stdout.log` 中最近一次 `START` 之后的记录。日志时间以 `Z` 结尾，使用 UTC。

| 日志记录 | 含义 |
| --- | --- |
| `WAIT Gemini 主程序拒绝辅助功能访问` | 检查 `gemini-allow` 对 Gemini 的权限。设为「询问」时，后台可能无法读取窗口，服务会在 15 秒后重启重试。 |
| `SKIP[GeminiAppLauncher]` | Mini Chat 暂无访问权限。服务每 60 秒复查一次，继续监控主窗口并保留会话冷却记录。 |
| `「取消 / 允许」卡片需手动确认` | 文件夹访问等请求可能显示这组按钮。默认留给用户确认，全自动模式可处理这类卡片。 |
| `跳转 AXPress -> err(-25200)` | macOS 返回通用错误。若后续出现 `已核实目标会话选中`，服务会继续检查该会话。 |
| `MISS 无法确认跳转` | 没有核实目标会话已选中，跳过本轮审批。默认连续失败后分别等待 60、120、300 秒再试。 |
| `SKIP[跳转后-非本机]` | 识别到其他电脑，默认 30 分钟内不再自动跳入。可对照日志里的设备名和 Gemini 的设备标记。 |
| `设备归属未确认` | 检测到设备控件，但没有读到可靠名称。服务暂缓确认，按普通重试间隔复查，不写入远程设备缓存。 |
| `远程联网授权需手动确认` | 配置关闭了自动联网授权，或卡片缺少可用的“在此对话中允许”按钮。服务不会改点“允许一次”。 |
| `目标不再选中` | 处理期间选中项改变或无法核实。服务停止本轮审批和切回，避免打断手动切换。 |
| `MISS 未发现允许按钮` | 跳转后多次扫描仍未匹配到可点击的确认按钮。检查会话是否在等待其他操作。 |
| `CLEAR 红旗已消失` | 本次检查中看到目标会话的红旗消失，未命中不计入冷却。这条记录不能证明服务点击了按钮。 |
| `PRESS[当前]` 或 `PRESS[跳转后]` | 服务尝试点击确认按钮。`ok` 表示辅助功能接口返回成功，任务是否继续需看 Gemini 的状态。 |
| `BACK[…]` | 这是切回原会话的结果。判断确认是否成功时，请看它之前的 `PRESS`、`SKIP`、`CLEAR` 或 `MISS`。 |

服务优先按 Gemini 提供的会话 ID 定位。旧版缺少 ID 时，只有去掉状态后缀后标题唯一才会重试点击，不使用备用选行。可运行 `./scripts/test.sh` 离线验证这些逻辑，测试不会操作 Gemini 或启动守护进程。

#### 在本机发起的任务为什么还要手动确认？

`ONLY_CURRENT_COMPUTER` 检查会话是否绑定了其他 Mac。关闭全自动模式时，`ALLOW_CHAT_REMOTE_NETWORK` 单独控制 Gemini 请求在可联网的远程电脑上运行任务时的对话授权。这两个选项默认都开启。看到 `SKIP[当前-远程联网授权需手动确认]` 时，仅重启服务或等待冷却结束都不会批准这张卡。

如果只想在本机执行，选择“不允许”，然后要求 Gemini 仅使用本机工具。若愿意授权远程执行，可按需选择“允许一次”或“在此对话中允许”。这两种选择都涉及远程执行，区别在于授权范围。

安装脚本保留已有配置。未启用全自动模式时，旧配置显式设置的 `ALLOW_CHAT_REMOTE_NETWORK=0` 仍然有效。**旧配置未写该项时，升级后会使用新的默认值 `1`。** 要采用仓库默认策略，请在 `~/.gemini-allow.conf` 中使用以下组合，并确认 `ALLOW_NEEDLE` 包含“在此对话中允许”，保存后重启服务。

```ini
AUTO_APPROVE_ALL=0
ONLY_CURRENT_COMPUTER=1
ALLOW_CHAT_REMOTE_NETWORK=1
```

服务根据 Gemini 的设备标记判断归属，没有设备标记的会话按本机处理。可用 `~/.local/bin/gemini-allow --probe` 查看生效的授权范围。如果联网卡片只提供“允许一次”，默认模式会留给你手动确认，全自动模式会选择该按钮。

#### 已核实跳转，却反复出现 `MISS`

普通冷却只针对持续带旗的待办。看到同一会话的红旗消失，或成功点击本机会话的确认按钮后，服务会清除该会话的未命中记录。再次带旗时，下一轮就可以检查。侧栏收起、会话滚出视口或同名无法区分时，服务保留原记录。外机任务的静默期由 `REMOTE_SKIP_SEC` 单独控制。

检查是否有其他自动确认工具在处理同一张卡片。例如，GeminiAutoConsent 即使关闭了后台跳转，也能在本服务打开会话后点击当前卡片。如果红旗在两次扫描之间消失又重现，服务仍可能把它当作同一条待办。`ONLY_CURRENT_COMPUTER` 仅约束本服务，其他工具仍可能点击外机任务。

若同时安装了 GeminiAutoConsent，可用以下命令核对进程、暂停标记和最近点击时间。其日志使用本地时间，对照本服务的 UTC 日志时需先换算时区。时间重合是排查线索，任务是否执行成功还要看 Gemini 的执行结果。

```bash
launchctl print "gui/$(id -u)/local.gemini.autoconsent" | grep -E 'state =|pid ='
support="$HOME/Library/Application Support/GeminiAutoConsent"
test -e "$support/PAUSED" && echo 'GeminiAutoConsent 已暂停'
grep '已自动点击' "$support/logs/consent.log" | tail -5 | cut -d '|' -f1
```

如果只保留 `gemini-allow`，运行 `./scripts/switch-to-gemini-allow.sh`。可用以下命令核对切换结果。

```bash
domain="gui/$(id -u)"
launchctl print-disabled "$domain" | grep -F 'local.gemini.autoconsent'
launchctl print "$domain/local.gemini-allow" | grep -E 'state =|pid ='
```

如需恢复 GeminiAutoConsent，先用 `launchctl enable "gui/$(id -u)/local.gemini.autoconsent"` 重新启用，再用 `launchctl bootstrap "gui/$(id -u)" "$HOME/Library/LaunchAgents/local.gemini.autoconsent.plist"` 加载服务。恢复前请留意两套工具同时点击的风险。

### 自定义配置 (`~/.gemini-allow.conf`)

未配置的选项使用默认值。修改后按上面的步骤重启服务以重新读取配置。

关闭全自动模式后，旧配置中的 `ALLOW_NEEDLE` 会覆盖默认动作。升级时可在该行末尾加上 `|在此对话中允许`，英文界面加上 `|Allow for this chat`。对话授权可能覆盖该对话之后的同类请求。此时保留 `ALLOW_CHAT_REMOTE_NETWORK=0` 可手动处理远程联网提示。

```ini
# 设为 1 后自动批准已识别的授权卡片，包括文件夹访问和远程联网。
AUTO_APPROVE_ALL=0

# 保留快捷键后缀以兼容旧版。新版会从这些配置项中提取对应动作，再校验按钮标识和同组拒绝按钮。
ALLOW_NEEDLE=在此对话中允许|Allow for this chat|在這個對話中允許|允許此對話使用|允许，键盘快捷键为 Command Return|允许一次，键盘快捷键为 Command Return|继续，键盘快捷键为 Command Return|Allow，键盘快捷键为 Command Return|Allow, keyboard shortcut Command Return|Allow once, keyboard shortcut Command Return|Continue, keyboard shortcut Command Return

# 默认自动点击本机会话中远程联网请求的“在此对话中允许”。设为 0 可改为手动确认。
# 该选项不改变 ONLY_CURRENT_COMPUTER 对绑定其他 Mac 的会话的限制。
ALLOW_CHAT_REMOTE_NETWORK=1

# 待办/异常会话标记
FLAG_NEEDLE=需要注意|Needs attention|需要處理

# 仅自动批准当前这台电脑的任务（默认 1 开启）
ONLY_CURRENT_COMPUTER=1

# 可选覆盖当前电脑名称（默认留空，自动读取系统 ComputerName）
# COMPUTER_NAME=

# 识别为其他电脑的带旗会话后不再重复跳转的静默期（秒）
REMOTE_SKIP_SEC=1800

# 后台跳转处理完毕（本机批准、非本机跳过或无允许按钮空跳）后自动切回原会话（默认 1 开启）
RETURN_TO_PREVIOUS_SESSION=1

# 同一条持续带旗的待办首次未命中后的冷却时间（秒），红旗消失后重置
SESSION_RETRY_SEC=60

# 每次切换或重试后等待选中状态更新的时间（毫秒，最少 400），核实选中后渐进重扫正文
SWITCH_WAIT_MS=800

# 日志心跳频率
HEARTBEAT_TICKS=25
```

---

## 卸载

如需彻底移除服务与插件：
```bash
./scripts/uninstall.sh
```

---

## 开源协议

本项目基于 [MIT 协议](LICENSE) 开源。
