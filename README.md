# Fuck Adobe
关闭ps警告弹窗
# Adobe 联网控制（Windows 防火墙）

一键禁止 Adobe 相关桌面程序、辅助进程和后台服务**主动出站联网**，并可一键撤回。

## 文件

| 文件 | 用途 |
| --- | --- |
| `Adobe-Network-Control.ps1` | 主脚本：发现、封禁、状态查看、撤回 |
| `禁止Adobe联网.cmd` | 双击一键封禁（自动请求管理员权限） |
| `恢复Adobe联网.cmd` | 双击一键撤回（自动请求管理员权限） |

请把三个文件放在同一文件夹。

## 使用方法

### 一键禁止

双击 **`禁止Adobe联网.cmd`**。

1. Windows 弹出 UAC 提示时选择“是”（脚本需要管理员权限才能写入防火墙）。
2. 脚本扫描并列出所有识别到的 Adobe 可执行文件。
3. 为每个可执行文件创建一条 Windows 防火墙**出站阻止**规则，立即生效。
4. 窗口会保留结果，按 Enter 关闭。

### 一键撤回

双击 **`恢复Adobe联网.cmd`**，确认 UAC 后，脚本只删除自己创建的规则，Adobe 程序和服务的网络访问随即恢复。重复撤回是安全的。

### 命令行（可选）

```powershell
# 禁止（非管理员运行时会自动请求 UAC 提权）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Adobe-Network-Control.ps1

# 撤回
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Adobe-Network-Control.ps1 -Undo

# 查看当前由本脚本管理的规则（只读，不提权）
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Adobe-Network-Control.ps1 -Status

# 仅演练扫描，不改任何设置
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Adobe-Network-Control.ps1 -DryRun

# 演练“撤回”将删除哪些规则
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Adobe-Network-Control.ps1 -Undo -DryRun
```

## 它究竟改了什么

- **只写入本机 Windows Defender Firewall 的规则**：每个识别到的 Adobe `.exe` 对应一条名为 `AdobeNetBlock-v1-<路径SHA-256前24位>` 的规则，规则组为 `AdobeNetBlock-v1`。
- 规则内容：方向 **出站**、动作 **阻止**、协议 **任意**、配置文件 **Any（域/专用/公用）**、状态 **已启用**、程序路径为该 `.exe` 的绝对路径。
- **不修改** hosts、DNS、代理、注册表设置、计划任务或任何 Adobe 文件；**不卸载**软件；**不禁用、不停止**任何服务；**不结束**任何进程。
- 撤回时仅按独有名称前缀 `AdobeNetBlock-v1-` 查找并删除本脚本的规则，其他软件、系统或用户自己的防火墙规则一概不动。规则保存在本机持久存储中，重启后仍有效，直到撤回。
- 重复“禁止”是幂等的：已生效的规则保留；被禁用或篡改的本脚本规则会被重建；已不存在/升级后改变路径的 Adobe 程序所对应的过期规则会被清理。

## 如何发现 Adobe 程序

脚本综合以下来源，取路径去重后统一封禁：

1. 常见安装目录：`Program Files\Adobe`、`Program Files (x86)\Adobe`、`Program Files\Common Files\Adobe`、`Program Files (x86)\Common Files\Adobe`、`ProgramData\Adobe`、用户 `AppData\Local\Adobe`、`AppData\Roaming\Adobe`、`AppData\Local\Programs\Adobe` 等。
2. 卸载注册表（HKLM/HKCU，含 32/64 位视图）中 Publisher 为 Adobe 或名称属于 Adobe/Acrobat/Creative Cloud 的条目，可覆盖安装在 `D:\` 等自定义盘符、中文目录或其他非默认位置的软件。
3. `App Paths` 中注册的主程序。
4. 当前正在运行的进程（可覆盖便携版或目录被改名的程序）。
5. 注册表服务项中，二进制文件位于 Adobe 目录或版本信息属于 Adobe 的后台服务，例如更新、正版验证、Creative Cloud 同步类服务。
6. 对上述 Adobe 目录递归枚举所有 `.exe`。Adobe 产品目录内随附的 `node.exe`、CEPHtmlEngine、WebView、许可/同步辅助程序等即使版本信息不属于 Adobe，也在封禁范围内，因为它们同样可能联网。

本次编写时在本机以 `-DryRun` 实测：共识别出 **72 个**可执行文件，包括默认目录中的 Creative Cloud 后台组件，以及自定义盘符上的 Photoshop 2027（`D:\PS\...`）、Illustrator 2021/2025（`D:\AI\...`）及其随附辅助程序。实际数量取决于已安装的 Adobe 产品与版本。

## 注意事项与边界

- **生效对象是出站连接**：覆盖 TCP、UDP 等所有协议的对外连接，包括 Adobe 后台服务。脚本不会关闭已运行的进程；若某个程序在封禁前已有活动连接，重启该程序（或注销/重启系统）可确保立即断开。建议先保存工作再执行。
- **预期影响**：Adobe 账号登录、云同步、云文档、正版验证、在线素材/字体、自动更新等功能可能不可用；本地编辑、打开本地文件等不依赖网络的功能通常不受影响。需要时随时撤回。
- **升级或新装后请重新运行“禁止”**：规则按可执行文件路径匹配。Adobe 更新/新装可能新增程序或改变路径，重新运行会补充新规则并清理过期规则。
- **不是“全网隔离”**：这是基于进程路径的 Windows 防火墙规则。浏览器访问 Adobe 网站、其他非 Adobe 程序访问 Adobe 服务、被注入到非 Adobe 宿主进程的代码、或脱离安装目录且未被注册/未运行的改名副本，不在此脚本的封禁范围。Windows 应用商店打包应用、第三方防火墙/VPN/杀毒软件接管网络过滤、域组策略禁用本地防火墙规则等情况也可能不受控。
- **系统要求**：Windows 10/11（或 Server 2016+），自带 `NetSecurity` 模块，服务 `MpsSvc` 与 `BFE` 正在运行。脚本兼容 Windows PowerShell 5.1，主脚本以 UTF-8 BOM 保存以便正确显示中文。
- **安全兜底**：脚本不需要备份文件即可撤回，因为它只创建带独有前缀的规则，不修改任何原有配置。若写入中途出错（例如个别规则创建失败），按提示重新运行“禁止”修复，或运行“恢复”清除本脚本已创建的全部规则。
- **退出码**（供自动化参考）：`0` 成功或无规则可撤回；`1` 出错/部分失败/UAC 被取消；`2` 未发现任何 Adobe 可执行文件（未修改防火墙）。

## 验证说明

已在 Windows PowerShell 5.1 下完成：语法解析检查；真实只读扫描演练（`-DryRun`、`-Status`）；以及带内存模拟防火墙的 71 项自测（创建、全量覆盖、幂等重跑、规则被篡改后的修复、过期规则清理、写入失败处理、演练撤回不落盘、完整撤回、其他规则不受影响、撤回后可再次封禁）。由于当前会话不是管理员，未在本机实际写入防火墙规则；双击启动器时会正常弹出 UAC，由你确认后才会真正生效。

