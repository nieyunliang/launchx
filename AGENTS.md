# LaunchX 仓库协作指南

安装和使用说明见 [`README.md`](README.md)。本文件记录在仓库中定位代码、验证改动和提交时应遵循的约定。

## 代码导航

| 路径 | 职责 |
| --- | --- |
| `Package.swift`、`Sources/LaunchX/` | SwiftPM 目标、工具链和平台要求；可执行入口只负责启动应用。 |
| `Sources/LaunchXCore/{App,Invoke}/` | 应用生命周期、菜单栏和程序坞入口，以及全局快捷键和触控板手势。 |
| `Sources/LaunchXCore/{Launchpad,Organize}/` | 面板窗口、网格、分页、拖拽和整理规则。 |
| `Sources/LaunchXCore/{AppSource,Models,Storage}/` | 应用索引和来源、设置和布局数据结构、持久化。 |
| `Sources/LaunchXCore/{SettingsUI,Onboarding}/` | 设置窗口和首次使用引导。 |
| `Sources/LaunchXCore/{Uninstaller,Actions}/` | 卸载扫描和回收，以及 Finder、Dock 操作。 |
| `Tests/LaunchXTestSupport/`、`Tests/LaunchX*Tests/` | 共用测试夹具和按领域拆分的测试。 |

## 修改约束

- 布局、设置和应用来源通过 `LayoutStore` 更新，不直接写 `store.json`。新增持久化字段时，考虑缺失字段的默认值、旧数据解码和未来版本只读保护；测试使用临时数据目录。
- 应用隐藏、取消隐藏和卸载后的布局收尾走 `LaunchpadModel`，避免只改持久化数据而遗漏界面状态。手动拖拽排序仅在「自定义」排序下启用。
- 唤起入口的可用性统一由 `EntryAvailability` 判定。修改入口开关或手势时，保留最后一个可用入口的保护，并考虑没有触控板或触控板断开的情况。
- 修改卸载逻辑时，保留路径边界校验、确认和废纸篓回收流程；验证使用临时文件或夹具，不操作真实应用和用户数据。
- `dist/` 和 `.build/` 是生成目录。调整打包资源时修改 `resources/` 或对应脚本，不直接修改产物。

## 验证改动

默认只验证本次改动直接影响的行为。优先用 `swift test --filter '<测试方法名或套件名>'` 运行相关用例。仅修改文档时无需跑测试。仅修改应用图标资源时，只验证图标编译和显示效果，不跑整个 `core` 组。

只有改动覆盖整组行为时，才运行 `./scripts/test.sh <组>`。除非用户明确要求，不运行全量常规测试、`all` 或无关分组。

| 分组 | 覆盖范围 |
| --- | --- |
| `core` | 布局、存储、索引、排序、网格、图标等核心逻辑。 |
| `model` | `LaunchpadModel` 行为和回归。 |
| `paging` | 翻页、捏合和手势识别。 |
| `uninstall` | 卸载、关联文件扫描和权限行为。 |
| `ui` | AppKit 窗口和 SwiftUI 视图挂载，会短暂开窗。 |
| `perf` | 开窗连续翻页的性能验证，约 100 秒。 |

不带分组时运行常规测试，默认不执行性能测试；`all` 包含性能测试。需要验证签名、权限、登录项或真实窗口行为时，使用 `./scripts/build-app.sh` 构建 `dist/LaunchX.app` 后，在有图形会话的 macOS 环境中手动验证。

## 提交代码

当用户只要求提交代码时，直接检查提交范围和改动内容，然后提交。默认不运行测试，也不把测试通过作为提交条件。用户明确要求测试时，按要求运行。
