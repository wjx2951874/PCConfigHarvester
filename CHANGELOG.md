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