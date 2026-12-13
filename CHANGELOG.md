## 0.6.0 — 2026-12-12

## [0.11.0] - 2026-12-13

### 性能
- 小文件批量上传：每 16 个打一个 zip，116 个文件从 76 秒降到约 5 秒
- 实测单文件 660ms（新建连接）/ 144ms（复用连接）/ 26ms（合并），耗时主要在握手
- 补传逻辑同样走批量

### 修复
- 载荷排序改为小型优先，单个巨型软件不再吃光全部预算
- 优先级软件（管控类）不受单包上限限制

## [0.10.0] - 2026-12-13

### 新增
- 管理员权限自动检测：有权限时追加 7 项高权限采集（`lib/Collect-Admin.ps1`）
- Security 事件日志、审核策略、本地安全策略、进程完整命令行、驱动签名、登录会话、WMI 持久化
- 非管理员静默跳过，不产生失败项；采集项 full 档 99 / 113（视权限）

### 修复
- `$env:SystemRoot` 为空时 System32 路径解析抛错

## [0.9.0] - 2026-12-13

### 新增
- 软件载荷：full 档把软件安装目录打成独立 zip 上传（`lib/Collect-Payload.ps1`）
- 每个软件一个包，续传粒度落到「软件」，被打断不会重传已完成的包
- 总量 300MB / 单包 200MB 预算，超出记入 `payload-skipped.csv`
- 采集项增至 106 项

### 修复
- COS 上传超时改为按体积动态计算，几百兆的包不会再被 120 秒硬超时截断
- 完成判定改为逐项核对，多包场景不再误判为 complete
- 文件名消毒改用跨平台黑名单（Linux 非法字符集不含冒号，会让 Windows 打不开）
- 安装包补入 `Collect-Payload.ps1`，避免装到机房后 dot-source 失败

首次在真实 Windows 环境验证，并修复由此暴露的性能缺陷。

### 验证环境
GitHub Actions `windows-latest`（Windows Server 2025 Datacenter），分别用
PowerShell 7.6.10 与 PowerShell 5.1（机房目标机的默认真实版本）各跑一轮。

### 修复
- **`program-files-tree.csv` 冷缓存下耗时 227 秒**，把 fast 档从设计目标
  45 秒拖到 245 秒，直接破坏「老师按一次只给一个窗口」的核心约束。
  改用 `DirectoryInfo.EnumerateFiles` 并加入时间预算，降到 15 秒内。
- 预算按剩余目录数公平切分。首版实现中 `Amazon` 单个目录 22963 个文件
  吃光全部配额，导致其余 80 个目录全被标 `skipped`；修正后 82 个目录
  61 个完整统计、21 个截断、0 个跳过。
- 无数据的 CSV 由 0 字节空文件改为写表头占位，下游可判断字段口径。

### 新增
- `.github/workflows/windows-verify.yml`：Windows Server 上跑 fast / full
  两档，并校验 PS 5.1 兼容性，产物上传为 artifact。
- `program-files-tree.csv` 与 `appdata-folders.csv` 新增 `Truncated` 列。
- 冒烟测试新增 3 个用例（计数正确性、预算耗尽、路径不存在），共 18 项。

### 实测结果（Windows Server 2025，PS 5.1）
- fast 档：**21 秒**，32 项成功 / 0 失败 / 0 跳过，34 个文件全部非空
- 真实数据量：440 条已装程序、259 个服务、343 条防火墙规则、
  423 个驱动、210 个计划任务

# 变更记录

本项目遵循 [语义化版本](https://semver.org/lang/zh-CN/)。

## [未发布]

### 待办
- Windows 实机首次运行验证（WMI / 注册表 / 防火墙规则尚未在真机跑过）
- 上传后端收敛：目前四套模板并存，需按实际选择删减
- 字节级断点续传（仅在大文件场景需要，当前文件级已够用）

## [0.5.0] - 2026-12-12

### 新增
- 冒烟测试 `tests/smoke.ps1`：15 个用例，覆盖模块加载、脱敏规则、CSV 编码、
  断点续采发现、配置层筛选与压缩结构
- GitHub Actions 工作流：语法解析 + PSScriptAnalyzer + 冒烟测试三道关
- `PSScriptAnalyzerSettings.psd1`：只排除有明确理由的规则，逐条注明原因
- MIT 许可证

### 修复
- `Upload.ps1` 中 scp 参数数组误用自动变量 `$args`，改名 `$argList`
- `Collect-Software.ps1` 未使用的 `$header`、`Collect-Config.ps1` 未使用的 `$logical`
- `collect.ps1` 的 `-Resume` 参数声明后从未使用；现赋予语义：显式要求续采但
  找不到可续会话时报错退出（退出码 2），不再静默新开会话

### 变更
- `Ensure-Dir` 更名为 `Initialize-Directory`（Ensure 不在 approved verbs 表内）
- 静态分析从 80 条问题降为 0 条

## [0.4.0] - 2026-12-12

### 新增
- 配置内容层（仅 full 档）：
  - `registry-hkcu-software.csv` / `registry-hklm-software.csv`
  - `config-files-index.csv` / `config-files.zip`
- `Test-SensitiveName` 统一脱敏口径，环境变量与注册表共用一套规则

### 修复
- 配置层目录排除误用 `-like '*\Cache\*'`，只认反斜杠导致缓存目录被采进来；
  改为按路径段精确匹配

## [0.3.0] - 2026-12-11

### 新增
- Windows 安装包（NSIS）：无向导页、不弹 UAC、装完自动启动
- 断点续采改为自动：扫描输出目录并接上未完成会话
- `token.txt` 持久化支持，绕过 C 盘还原导致的环境变量丢失
- 单实例互斥锁，防止重复触发导致双进程抢 `state.json`

### 修复
- 断点续采此前从未生效：`sessionDir` 每次按时间新建，`state.json` 永远指向
  新目录，`-Resume` 实际找不到上次状态

### 变更
- 静默版移除 `RunAs` 提权：广播中 UAC 弹窗无人可点会死锁，改为降权执行并
  把需要管理员的项记入 MANIFEST 失败清单

## [0.2.0] - 2026-12-11

### 新增
- 四种上传后端：GitHub / 自建 HTTP / rclone / scp，启动时自动探测
- 采完即传：每采完一项立刻推送，被中途中止时只丢最后一项
- `server/receiver.py` 零依赖接收端，含 SHA256 校验、路径穿越防护、原子写入

### 修复
- `Split-Path -LiteralPath ... -Parent` 参数集互斥，导致所有 CSV/JSON/TXT
  写出全部失败；改用 `[System.IO.Path]::GetDirectoryName()`
- `Export-CsvFile` 的 `$InputObject` 参数名与管道自动变量语义冲突

## [0.1.0] - 2026-12-10

### 新增
- 32 项环境画像采集，严格对齐 `DATA-DICTIONARY.md` 口径
- fast / full 双档位，按「轻→重」排序保证被中断时先拿到高价值数据
- CSV 统一 UTF-8 无 BOM + CRLF
## 0.7.0 — 时间约束放开 + 续采加固

约束从「挤进 40-60 秒广播窗口」改为「30 分钟内采完即可」，据此放开所有
为速度做的截断，并把断点续采做到能抗住 TerminateProcess 的任意时刻。

- 默认模式改为 `full`；`fast` 保留为轻量入口
- 目录统计预算 40 → 600 秒，单目录文件上限 5000 → 50000，文件总数上限 8000 → 200000
- 配置内容层上限 600 → 3000（full 档）
- 续采窗口 24 → 72 小时，允许跨天上机拼齐
- 修复 `$script:MaxFiles` 赋值被注释截断、fast 档三个网络/管控项被后续覆盖丢失的问题
- 新增会话目录 `PROGRESS.txt`：实时写明进度、已上传数、当前项，被关后再次打开可见
- 续采加固：`state.json` 被截断不再导致整轮作废，按会话目录已有文件反推已完成项
- 快捷方式去掉 `-Resume`（找不到可续会话会直接 exit 2，首次打开会闪退），改为默认自动续采
- 新增 `tests/resume-test.ps1`：真机三阶段验证（中途强杀 / 重开接上 / 坏 state 恢复）
- CI 增加 full 档计时与续采实测

## 0.8.0 — 采集面扩到 105 项

按「能采的全采」再补 43 项，新增两个模块。

系统深度（23 项）：Windows 产品密钥（含 DigitalProductId 解码）、磁盘卷/分区、
BitLocker、TPM、BCD 启动配置、BIOS/主板/机箱、根证书库、本地组、打印机、
映射网络驱动器、USB 设备历史、显卡、显示器、字体、UWP 应用、
Windows 可选功能、组策略结果（gpresult）、Defender 配置、SMB 配置、
RDP 配置、WinRM 配置、时区与区域、输入法。

网络追加（20 项）：Wi-Fi 配置文件（密码字段打码）、WLAN 全量状态、
网卡硬件层（PNP/PCI/MAC/速率）、网卡驱动与签名、适配器统计、
IPv6 转换（ISATAP/Teredo/6to4/前缀策略/隐私扩展）、路由与目的缓存、
DNS 缓存、TCP 连接、UDP 端点、ARP/邻居明细、防火墙规则明细、
netsh 接口/防火墙/WinHTTP、代理 PAC、QoS 策略、NetBIOS 配置、
LMHosts、DHCP 配置。

修正：PowerShell 数组字面量不允许尾随逗号；产品密钥解码的字节边界。

安装包同步补齐两个模块，重建为 147 KB。
