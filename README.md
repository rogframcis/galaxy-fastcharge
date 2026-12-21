# Galaxy FastCharge (`s25u_fastcharge`)

三星 Galaxy 通用（`sec_battery`：S21–S25 / Fold / Flip / Tab）亮屏满血快充与真实温控接管模块，附带 KernelSU WebUI 与事件驱动原生 C 守护进程 `s25fc_daemon`。

## 核心特性

- **通用硬件适配**：自动识别 `sec_battery` 主充 / 直充 IC（已在 `SM-S938B` `MAX77775 + SM5443`、`SM-S9160` `MAX77705 + PCA9481` 实机验活），并自动适配 `current_now` 的 `mA` / `µA` 量程（优先使用 `batt_current_ua_now`）。
- **零打扰事件驱动**：原生 C 守护进程（`src/s25fc_daemon.c`）通过 netlink / `poll` 事件唤醒，未插电时 `0%` CPU 深度休眠，PSS 约 `0.2 MB`。
- **真实温度与硬件硬上限**：保留 100% 真实温度上报；一旦触及可配置交还阈值或不可绕过的硬件安全上限，立即交还原厂温控保护。
  - 可配置 `HANDOVER_TEMP`：`38.0–46.0°C`（默认 `45.0°C`）
  - 可配置迟滞恢复 `RECOVERY_HYST`：默认 `2.0°C`
  - 不可绕过硬上限：电池 `46.5°C`、USB `48.0°C`（`44.0°C` 恢复）、主充/直充 IC `62.0°C`（`56.0°C` 恢复）
- **应用级旁路供电**：支持关闭（`0`）、全局常开（`1`）、指定应用前台自动开启（`2`，`bypass_apps.list`），带最低电量保护 `BYPASS_MIN_SOC`（默认 `20%`）。
- **KSU WebUI & Action 开关**：内置 `webroot/` 实时遥测与调参界面，支持模块 `action.sh` 一键启停。

## 安装与使用

1. 前往 [Releases](../../releases) 下载 `s25u_fastcharge-v1.4.0.zip`。
2. 在 KernelSU / APatch / Magisk 中刷入并重启。
3. 打开 KernelSU 模块 WebUI 查看实时功率/温度/IC 状态并调整参数；配置文件持久化在 `/data/adb/s25u_fastcharge/config`。

默认配置（`module/common/config.default`，温度单位为 `0.1°C`）：

```sh
ENABLED='1'
HANDOVER_TEMP='450'
RECOVERY_HYST='20'
PREVENT_SYS_THROTTLE='1'
BYPASS_MODE='0'
BYPASS_MIN_SOC='20'
SPOOF_LCD_OFF='1'
SKIP_SWELLING_42C='1'
POLL_CHARGING='2'
```

## 从源码构建

需要 Android NDK（`r26+`，推荐 `r29`）和 Python 3（仅用于生成 Unix LF 权限压缩包）。

### Windows (PowerShell)

```powershell
$env:ANDROID_NDK_HOME = "C:\path\to\android-sdk\ndk\29.0.14206865"
.\build.ps1
```

### Linux / macOS

```bash
export ANDROID_NDK_HOME=/path/to/android-sdk/ndk/29.0.14206865
./build.sh
```

输出文件：`out/s25u_fastcharge-v1.4.0.zip`。

## 免责声明与许可

修改充电温控与旁路策略存在发热及电池老化风险，请确保散热良好并勿擅自调高源码中的硬上限常量。本项目以 [MIT License](LICENSE) 开源。
