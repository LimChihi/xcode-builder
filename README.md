# Xcode Builder

在 macOS 菜单栏构建、运行 Xcode 工程，并查看编译输出和运行日志。需要 macOS 14 或更高版本。

## 使用

1. 用 Xcode 16 或更高版本打开 `XcodeBuilder.xcodeproj`，选择 My Mac，按 ⌘R 启动。
2. 点击菜单栏图标，按 ⌘O 打开 `.xcodeproj` 或 `.xcworkspace`。
3. 选择 Scheme 和设备，按 ⌘B 构建、⌘R 构建并运行。

Scheme 和设备菜单顶部的“最近使用”分别保留当前工程最近选择或构建时使用的 3 项。

## 同时运行多个 App

编译或运行期间，可以直接切换工程、Scheme 或设备，再按 ⌘R。同一工程的不同 target 通过各自的 Scheme 选择。每个组合有独立的进程和日志。构建按提交顺序排队，已启动的 App 可以同时运行。

- 面板下方只显示其他任务。点击一行切回该任务，右键可直接打开它的控制台。
- ⌘. 只停止当前选择或取消它的排队。也可以用行尾按钮单独停止其他任务。
- 后台失败的任务会保留到查看为止。点击行尾的终端图标即可查看日志。

同一台模拟器或真机上，两个 App 需要不同的 Bundle ID 才能同时运行。

## License

[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)
