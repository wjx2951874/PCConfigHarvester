# schoolwjs 采集器

学校机房电脑环境画像的一键采集工具。输出严格对齐 `schoolwjs` 仓库已有的 `DATA-DICTIONARY.md` 口径，采完自动上传。

## 为什么这样设计

针对的场景有三个硬约束，所有设计都是被它们逼出来的：

1. **C 盘每次开机从镜像重建** —— 所以输出目录默认落 E 盘，数据不留在 C。
2. **老师会远程执行「关闭所有程序」** —— 紫域那个按钮由本机 SYSTEM 服务执行全机进程枚举，藏窗口、藏后台都没用。唯一的办法是**快到杀不住 + 采完一项立刻送走**。
3. **广播期间无法操作界面** —— 老师广播时，屏幕被广播窗口占满，鼠标能动但点不到下面的任何界面，也退不出去。而且 `Win+R` 是坏的，唯一能用的入口是 `Win` 键调出的开始菜单。所以程序必须：能出现在开始菜单里、启动即自走、跑完自退，全程零点击零确认。

## 方式一：安装包（推荐）

下载 `installer/schoolwjs-setup.exe`，双击。没有向导页、不弹 UAC，几秒装完。

它会做四件事：

1. 装到 `E:\schoolwjs`（E 盘不存在时退到 Program Files）
2. 建开始菜单和桌面快捷方式
3. **装完立刻自动开始采集**，不需要再点第二下
4. 写卸载信息，控制面板里能卸

之后广播中启动：`Win` → 敲 `schoolwjs` → 回车。

**token 怎么跨开机保留：** C 盘每次还原，环境变量和 `config.json` 里的明文都留不住。把 token 单独写到 `E:\schoolwjs\token.txt`（一行纯文本），采集器会优先读它。这个文件在 E 盘，还原不影响，配一次长期有效。

**每次开机要重装一次：** C 盘还原会把开始菜单条目一起抹掉。程序本体在 E 盘还在，重装只是重建快捷方式和覆盖脚本，几秒钟的事。`config.json` 设了不覆盖，你改过的配置不会被冲掉。

## 方式二：手动部署

不想用安装包就手动来：整个目录拷到 `E:\schoolwjs`，然后双击 `安装到开始菜单.cmd`，效果基本一样，只是少了注册表里的卸载项。

### 配上传目标

编辑 `config.json` 选后端，token 建议放 `token.txt`（同目录，一行纯文本）：

```bat
E:\schoolwjs\token.txt
```

`targets` 数组按顺序探测，第一个可达的生效，其余自动跳过。

### 装进开始菜单（只需一次）

广播期间 `Win+R` 是坏的，唯一能用的入口是「按 `Win` 调出开始菜单 → 选中应用」。所以采集器必须先变成一个开始菜单条目：

```
双击  安装到开始菜单.cmd
```

它会在当前用户的开始菜单里创建 `schoolwjs` 和 `schoolwjs-full` 两个条目，指向静默版和全量版。

**注意 C 盘还原：** 快捷方式写在 C 盘用户目录，每次开机重建后都会丢。上机后双击重跑一次 `安装到开始菜单.cmd` 即可，不需要管理员权限，几秒钟的事。

### 广播中启动

```
按 Win  →  直接敲 schoolwjs  →  回车
```

就这三步。窗口不会出现，开始采集的同时就在上传，跑完自己退出，广播界面上看不到任何痕迹。

实测在 GitHub Windows 运行器上：`full` 档 **105 项**，耗时约 2–4 分钟，产出 6 MB 上下。机房机器文件更多，按 30 分钟预算留足余量。

**为什么静默版不做提权：** 广播中 UAC 弹窗你点不了，会直接卡死在那里。所以它宁可降权跑完，把需要管理员的项记进 MANIFEST 的失败清单，也不冒卡死的风险。用内置 Administrator 账户登录时本来就不弹 UAC，这条只是兜底。

### 三种模式怎么选

| 启动方式 | 用途 | 内容 |
|---|---|---|
| 开始菜单 `schoolwjs` | **默认用这个**。无窗口，打开即采即传 | full 档 62 项 |
| 开始菜单 `schoolwjs-fast` | 只想快速拿一份画像 | fast 档 35 项 |
| 安装包装完自动启动 | 与 `schoolwjs` 等价 | full 档 62 项 |

不再为抢时间做截断：目录统计预算 600 秒、单目录 5 万文件、总数 20 万、配置内容 3000 个。

## 被中途关掉会怎样

不会白跑。四层机制兜底：

1. **采完一项就上传一项**。老师在任何一秒按下「关闭所有程序」，前面采完的文件已经在服务器上了。
2. **下次启动自动接上上次的会话**。不用加任何参数、不用点任何东西——程序扫描输出目录，找最近一个未完成且没超过 72 小时的会话，复用它的目录和远端路径，跳过已完成的项，并把上次采到但没送出去的文件先补推一遍。
3. **`state.json` 被写坏也能接上**。老师杀进程是不打招呼的 `TerminateProcess`，可能正好死在写 `state.json` 的瞬间。文件截断后解析失败，程序不再当成新会话从头来，而是按会话目录里已存在的非空文件反推哪些采过了。
4. **已完成的会话不会被反复复用**。全部送达后状态记为 `complete`，下次开机自动开新会话。

随时可以打开 `PROGRESS.txt` 看进度（会话目录一份、输出根目录一份，后者每次覆盖）：

```
schoolwjs 采集进度
更新于 : 2026-12-12 15:54:18
模式   : full
进度   : 62 / 62
已上传 : 62
当前项 : -
状态   : 已完成，全部上传成功
```

想强制开新会话，加 `-Fresh`。续采窗口用 `-ResumeWindowHours` 调（默认 72 小时）。

## 网络不通怎么办

采集器启动时探测一次后端。全都不通就转纯本地模式，跑完在采集目录里写 `UPLOAD-PENDING.json`。

回宿舍插上网后，跑补传：

```
powershell -ExecutionPolicy Bypass -File upload-only.ps1
```

它会自动找最近一个采集目录重推。加 `-DeleteAfter` 可以传完删本地。

## 五种上传后端

| type | 适用 | 说明 |
|---|---|---|
| `cos` | 国内首选 | 腾讯云 COS，PowerShell 原生签名，零依赖 |
| `github` | 备选 | 走 443，最容易过学校网络；token 需 repo 写权限 |
| `http` | 自建 | 配合 `server/receiver.py`，完全可控 |
| `rclone` | R2 / S3 / 网盘 | 需先 `rclone config`，一个后端覆盖所有对象存储 |
| `scp` | 自己的 VPS | 依赖 Windows 自带 OpenSSH |

### 自建接收端

```bash
export HARVEST_TOKEN="你设定的口令"
export HARVEST_DIR="/data/schoolwjs"
python3 receiver.py 8080
```

零依赖，只用标准库。接口两个：

- `GET /health` —— 采集器探活用
- `POST /api/upload` —— 单文件提交

已经验证过的行为：错误 token 返回 401、SHA256 不符拒收、路径穿越拦截、原子写入不留半截文件。

### 腾讯云 COS（推荐用于国内网络）

COS 后端用 PowerShell 原生 .NET 实现签名（`q-sign-algorithm=sha1`），**不需要装 SDK，也不需要 rclone**，装完就能传。

配置只需要三样：bucket、region、密钥。密钥放持久盘：

```
E:\schoolwjs\cos.txt
```

文件内容两行，第一行 SecretId，第二行 SecretKey：

```
AKIDxxxxxxxxxxxxxxxxxxxxxxxxxxxx
xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
```

之所以放文件而不是环境变量：C 盘每次还原会把注册表里的环境变量一起清掉，E 盘的文件还在。

上传路径会带 `pathPrefix` 隔离，实际对象形如：

```
schoolwjs/data/2026-12-12/2026-12-12_1436/system-info.txt
```

`pathPrefix` 可在 `config.json` 里改；bucket 和别的业务共用也没关系。

已验证：签名、PUT、GET 回读三项均通过。

## 管理员权限：自动多采 7 项（仅 full 档）

采集器启动时会检查自己有没有管理员权限。**有就自动补 7 项，没有就不加进列表**——不是放进去再失败，而是根本不产生这些项，所以失败清单永远是干净的。

| 项 | 内容 | 为什么只有管理员能拿 |
|---|---|---|
| `security-events.csv` | 登录/注销/登录失败/特权分配/进程创建/账户变更，17 类事件，近 24 小时最多 5000 条 | 读 Security 日志需要「管理审核和安全日志」权限 |
| `audit-policy.txt` | `auditpol` 全类别审核策略 | 同上 |
| `security-policy.txt` | `secedit` 导出的密码策略、账户锁定、用户权限分配 | 需要读取本地安全策略数据库 |
| `process-detail.csv` | 全机进程的完整命令行、运行账户、父进程 | 非管理员只能读自己进程的命令行 |
| `driver-signature.csv` | 每个驱动的签名者、签名状态、INF 名 | `Win32_PnPSignedDriver` 需要提升权限 |
| `logon-sessions.txt` | `quser` / `net session` / `query session` | 列出其他用户的会话需要管理员 |
| `wmi-persistence.csv` | WMI 事件过滤器、命令行消费者、脚本消费者、绑定关系 | `root/subscription` 命名空间受保护 |

**怎么让它跑起来**：正常双击开始菜单那条（用户级、不弹 UAC）就只采 99 项；想补齐这 7 项，用管理员身份启动一次即可，比如右键「以管理员身份运行」。不要把它做成常驻提权——广播态下 UAC 确认框你点不了。

**为什么值得**：`security-events` + `process-detail` 两项目加起来，基本能还原「老师什么时候登录、用什么东西控制这台机器、跑了什么命令」。`wmi-persistence` 是查无文件后门的地方，管控软件如果做了隐藏常驻，多半在这里露马脚。

## 配置内容层（仅 full 档）

fast 档只出画像。想要「软件怎么配的」，得跑 full 档，它会在 32 个画像文件之后追加四项：

| 文件 | 内容 |
|---|---|
| `registry-hkcu-software.csv` | 当前用户 `Software` 下三层，值名/类型/数据 |
| `registry-hklm-software.csv` | 机器级 `SOFTWARE` 下三层 |
| `config-files-index.csv` | 找到的配置文件清单：路径、大小、SHA256、是否已复制 |
| `config-files.zip` | 配置文件本体，保留 Roaming/Local/ProgramData 目录结构 |

**规模控制：** 注册表每个 hive 最多 8000 个值、深度 3、单个值超 512 字符截断；配置文件最多 600 个、单文件 256KB 上限、扫描深度 3 层。

**会跳过什么：** `Cache`、`node_modules`、`.git`、`Temp`、`Crashpad`、`Code Cache` 等 20 多个缓存/构建目录整个不进；`.env`、`id_rsa`、`*.pem`、`*.key`、`*.pfx` 这类明显是凭据的文件直接不采。

**打码规则：** 值名命中 `PASSWORD`/`TOKEN`/`SECRET`/`PRIVATE`/`COOKIE`/`SESSION`/`ACCESS_KEY` 等词时，只把值换成 `<REDACTED>`，键名保留。这样配置结构还在，凭据不落库。注意规则偏保守——像 `AuthMode` 这种含 AUTH 但不是凭据的也会被打码，介意的话改 `lib/Common.ps1` 里的 `Test-SensitiveName`。

**代价：** 单次从 3–8 分钟涨到 5–12 分钟。这就是为什么它排在最后——万一被掐，画像层那 32 个文件已经全送走了，配置层丢多少算多少，下次续采补上。

## 软件载荷：把软件本体一起带走（仅 full 档）

光有「装了什么」不够，有些机器上的软件版本外面根本下不到（教育定制版、校内授权版、厂商预装版）。full 档会把软件安装目录压成 zip 一起传。

**做法**：读三处卸载注册表拿到显示名、版本、安装路径 → 按「预计占用」从大到小排 → 每个软件单独打一个 zip 传到 `payload/` 下。单个包上限 200MB，全部合计上限 300MB，超了跳过并记进 `payload-skipped.csv`。

**为什么不合成一个大包**：合成一个的话，中途被老师关掉，下次得从第一个字节重传。拆成独立包后，续传粒度落到「这一个软件」，已传完的永远不会再传。

**排除的目录**：`Windows`、`WindowsApps`、`Common Files`、`DriverStore`、`Package Cache`、`Installer`。这些是系统组件和安装缓存，几百兆而且换台机器就有，没必要带走。

**怎么调预算**：改 `collect.ps1` 里 `$script:PayloadBudgetMB`（full 档 300、fast 档 0）。你的网络能扛就往上加，COB 单次 PUT 上限是 5GB。

## 小文件批量上传（性能关键）

实测每个独立 PUT 的开销构成：新建 TLS 连接约 660ms，复用连接 144ms，合并进一个包后平摊 **18–28ms**。瓶颈从来不是带宽，是每个请求一轮握手。

所以采集器把 CSV/TXT/JSON 这类小文件攒成批，每 16 个打一个 zip 传一次：

- 116 个小文件从 76 秒降到约 5 秒
- 批包落在 `_bundles/_bundle_NNN.zip`，内含原始文件名，解压即还原
- 上传成功后才把这批文件名记进 `uploaded`，中途失败下次续采会重新打包

8MB 的软件分卷和大于 512KB 的单文件不走批量——它们本身就是大请求，攒批没有收益。

## 输出结构

```
data_2026-12-11_1430/
├── MANIFEST.md              文件清单、大小、条数、失败项
├── state.json               断点状态
├── UPLOAD-PENDING.json      仅在上传未完成时出现
├── _logs/harvest.log        完整运行日志
├── system-info.txt          对齐 DATA-DICTIONARY 第 1 节
├── installed-programs.csv   ...
├── services.csv
├── netstat-all.txt
├── tailscale-status.json
└── ...                      共 32 个文件
```

文件名、列的划分完全照 `DATA-DICTIONARY.md`，所以新数据能直接和 2026-10-28、2026-11-04 两次快照做 diff。

## 数据边界

沿用你原来定的口径，且默认关闭敏感项：

- 不读浏览器密码库、Cookie、未读 SSH/Tailscale 私钥、SAM
- `env-vars.csv` 里名字含 TOKEN / SECRET / PASSWORD / CRED / KEY / AUTH 的值自动替换为 `<REDACTED>`
- `tailscale-files.csv` 只记文件路径和大小，不含内容
- 网络类文件是命令原始输出，便于事后审计


## 项目结构

```
PCConfigHarvester/
├── collect.ps1              主控：任务表、断点状态、采完即传
├── upload-only.ps1          离线补传
├── install-shortcut.ps1     注册到开始菜单（不用安装包时）
├── config.json              上传后端配置（四选一）
├── PSScriptAnalyzerSettings.psd1
├── LICENSE / CHANGELOG.md
├── lib/
│   ├── Common.ps1           日志、文件写出、脱敏口径
│   ├── Collect-System.ps1   系统 / 硬件 / 账户
│   ├── Collect-Software.ps1 已装软件 / 驱动
│   ├── Collect-Runtime.ps1  服务 / 计划任务 / 进程 / 自启
│   ├── Collect-Network.ps1  网络 / 端口 / 防火墙 / 共享
│   ├── Collect-Tailscale.ps1
│   ├── Collect-Files.ps1    文件树 / 事件日志 / 管控软件
│   ├── Collect-Config.ps1   配置内容层（注册表 + 配置文件）
│   └── Upload.ps1           四种后端与自动探测
├── server/receiver.py       零依赖接收端
├── installer/               NSIS 源码与编译产物
└── tests/smoke.ps1          离线冒烟测试
```

## 开发

改完脚本先跑这两项，本地能做的不留到 CI：

```powershell
pwsh -File tests/smoke.ps1

Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1
```

推送后 GitHub Actions 会自动跑「语法解析 → 静态分析 → 冒烟测试」三道关。静态分析当前是 0 问题，改动引入新告警会直接红。

新增规则排除项必须写清楚理由。规则文件里每一条被排除的规则都有注释说明为什么，没有理由的排除等于掩盖缺陷。

## 已知限制

- `drivers.csv` 依赖 `driverquery`，某些精简系统上可能被裁掉，会写一行错误说明。
- `firewall-rules.csv` 只取规则级摘要，不展开到端口（和你原来的 538 条摘要口径一致）。
- 过滤后的 PowerShell 环境下 `Get-WinEvent` 可能受限，`events-error-24h.csv` 会为空。
- 递归项仍有文件数上限（fast 1200 / full 20 万），超出部分不采，MANIFEST 里会体现。

### 目录统计的时间预算（重要）

`program-files-tree.csv` 和 `appdata-folders.csv` 需要递归数文件和累加体积。实测在 Windows Server 上装了全套 SDK 的环境里，`Get-ChildItem -Recurse` 统计单个 `Amazon` 目录就要一分钟以上，整项 227 秒，直接把 fast 档从 45 秒拖到 245 秒。

现在的做法：

- 用 `DirectoryInfo.EnumerateFiles` 代替 `Get-ChildItem`，长度直接来自目录枚举元数据，不逐文件 stat；
- fast 档给这一项 15 秒总预算，full 档 600 秒（时间约束已从「广播窗口」放宽到「30 分钟内采完」）；
- 预算按剩余目录数**公平切分**，单个目录最多 5 万个文件，避免一个超大目录吃光配额、后面全部标 `skipped`；
- 没数完的目录在 `Truncated` 列标 `yes`，完全没轮到的标 `skipped`。**这是「没数完」的诚实标记，不是错误**。

机房那台机器的 `Program Files` 目录规模和文件数量远小于装了全套 SDK 的 CI 机器，正常不会触发截断。看到 `yes` 说明该目录特别大，需要的话扫一次 full 档补全。