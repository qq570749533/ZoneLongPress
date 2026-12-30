# 交互壁纸补丁

交互壁纸补丁：Zone 长按切换壁纸包，短按静态/视频/关闭三态循环（thin arm64e / RootHide）

## 基本信息

- 包名：`com.iosdump.zone.longpress`
- 当前版本：`1.2.1`
- 架构：`iphoneos-arm64e`
- 依赖：`firmware (>= 15.0)`
- 构建：GitHub Actions，Intel 免 brew（macos-15-intel）

## 详细说明

Zone 插件的**附加 Hook**，对应成品包内的 `ZoneLongPress.dylib`，负责控制中心 Zone 模块的手势交互：

- **短按**：三态循环 —— 静态壁纸 → 视频壁纸 → 关闭 → 静态壁纸。
- **长按**（静态/视频激活态生效，关闭态不切）：在壁纸包目录内按名称排序循环切换下一个壁纸包。

deb 显示名（control `Name`）：**交互壁纸补丁**；工程名与 dylib 名保留 `ZoneLongPress`。

## 文件

| 文件 | 说明 |
|---|---|
| `Tweak.x` | Hook 主源码（Objective-C++，ARC） |
| `Makefile` | Theos 工程配置，注入 SpringBoard，单切片 arm64e |
| `ZoneLongPress.plist` | Substrate Filter，目标进程 `com.apple.springboard` |
| `control` | deb 元数据（包名 `com.iosdump.zone.longpress`，版本 1.2.0） |
| `.github/workflows/build.yml` | GitHub Actions 编译出包 |

## 关键约定

- 偏好域（NSUserDefaults）：`com.iosdump.zoneprefs`
- Darwin 通知：`com.iosdump.zoneprefs/ReloadPrefs`
- 偏好文件：`/var/mobile/Library/Preferences/com.iosdump.zoneprefs.plist`
- 壁纸包目录兜底：`/var/mobile/Library/Preferences/com.iosdump.zone.media/Wallpapers`
- 模块类名：`ZoneCCModule`；面板控制器：`CCUIToggleViewController`；按钮视图：`CCUIButtonModuleView`

## 本地编译

```bash
make package
```

## 出包

推送后由 GitHub Actions（macos-latest + Theos 16.5 SDK）自动编译、ad-hoc SHA256 签名、xz -9 压缩，产物见 Actions 的 `ZoneLongPress-deb` 构件。

## 说明

- 本仓库**不包含** Zone 本体源码。本体 `Zone.dylib`（ZoneCC 控制中心模块 + `ZonePrefs` 设置面板）来自上游 iosdump，成品为未改二进制，不在本仓库内。
