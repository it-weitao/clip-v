# ClipV — macOS 剪贴板历史工具设计方案

- **日期**：2026-11-26
- **目标平台**：macOS（Apple Silicon / macOS 14+）
- **应用形态**：独立菜单栏 `.app` 应用（`LSUIElement = true`，不占 Dock 栏与 `Cmd + Tab`）
- **核心唤起热键**：`Option + V`

---

## 1. 背景与目标

macOS 原生剪贴板仅保留最新一次复制的内容，缺少类似 Windows `Win + V` 的剪贴板历史面板。本项目旨在打造一款轻量、零打扰、原生体验的 macOS 剪贴板历史工具，支持**纯文本、图片、图文混排内容**的无损记录与光标跟随快速粘贴。

### 核心设计目标
1. **无感常驻**：后台常驻内存控制在 `15~30MB`，轮询 CPU 占用趋近于 `0%`。
2. **图文混排 100% 无损**：完整保留复制时的多通道格式快照（`HTML`、`RTFD` 富文本附件、图片、纯文本及第三方应用私有富文本格式），支持原样粘贴与纯文本粘贴切换。
3. **顺手直达**：按下 `Option + V` 在输入光标附近弹出适中宽度（`440 × 500pt`）面板，不抢夺原窗口焦点，选中后自动粘贴到当前输入框。
4. **克制干净**：普通历史最多保留 **50 条** 且最长保留 **7 天**，置顶（Pin）内容永久保留；自动忽略密码管理器等敏感内容。

---

## 2. 技术栈选型

采用 **纯原生 Swift + AppKit + SwiftUI** 路线，无需重型跨平台运行时，直接通过 Swift Package Manager 与打包脚本构建独立 `ClipV.app`：

| 层级 | 技术方案 | 选型原因 |
| :--- | :--- | :--- |
| 应用宿主与悬浮窗 | AppKit (`NSApplication`, `NSPanel`) | `.nonactivatingPanel` + `.fullScreenAuxiliary` 可在不抢夺原输入焦点的前提下悬浮于任意窗口（含全屏应用）上方 |
| 面板界面 | SwiftUI + `NSVisualEffectView` | 原生毛玻璃深浅色自适应，开发列表、实时搜索框与缩略图卡片高效简洁 |
| 全局热键 | Carbon `RegisterEventHotKey` | 系统级拦截 `Option + V`（`kVK_ANSI_V` + `optionKey`），彻底阻止原输入框输出默认字符 `√` |
| 剪贴板监听与快照 | AppKit `NSPasteboard` | 直接读写多 `NSPasteboardItem` 及其全部 UTI 二进制数据，无损还原图文混排 |
| 光标定位与模拟粘贴 | ApplicationServices (`AXUIElement`) + CoreGraphics (`CGEvent`) | 精准读取当前焦点输入光标坐标，回退鼠标坐标；通过虚拟 `Cmd + V` 实现一键直贴 |
| 本地持久化 | 系统内置 `SQLite3` + 本地文件缓存 | 元数据与全文检索走轻量 SQLite，图片与多通道原始二进制走独立文件按需加载 |
| 开机自启 | ServiceManagement (`SMAppService`) | macOS 标准登录项注册接口 |

---

## 3. 整体架构与模块划分

```text
ClipV.app
├── AppDelegate & MenuBarController   # 菜单栏图标、暂停记录开关、开机自启、辅助功能权限引导
├── ClipboardMonitor                  # 250ms changeCount 轮询、隐私过滤、剪贴板多格式提取
├── HistoryStore                      # SQLite 元数据管理、Payload 快照文件读写、去重与淘汰清理
├── HotkeyService                     # Carbon 全局热键 Option + V 注册与回调
├── CaretLocator                      # AXUIElement 输入光标坐标探测 + 鼠标坐标回退 + 屏幕防溢出计算
├── FloatingPanelController           # NSPanel 生命周期、焦点保持、键盘导航事件分发
├── PasteService                      # 快照回写 NSPasteboard、防自循环标记、CGEvent 发送 Cmd + V
└── Views (SwiftUI)                   # 搜索栏、历史记录卡片（文本/图片/图文混排）、快捷提示底栏
```

### 各模块关键职责
1. **`AppDelegate & MenuBarController`**
   - 启动时隐藏 Dock 图标，挂载右上角系统菜单栏图标。
   - 菜单项包含：打开剪贴板面板（`Option + V`）、暂停/恢复记录、清空未置顶历史、开机自启开关、辅助功能权限状态检查、退出应用。
2. **`ClipboardMonitor`**
   - 每 `250ms` 检查 `NSPasteboard.general.changeCount`（仅整数对比）。
   - 过滤自回写标记、密码管理器敏感标记与纯 Finder 文件引用，提取文本摘要、首图缩略图及全量 UTI 快照交给 `HistoryStore`。
3. **`HotkeyService`**
   - 注册 `Option + V` 热键，触发面板「呼出 / 收起」切换。
4. **`FloatingPanelController` & `CaretLocator`**
   - 呼出瞬间记录当前前台应用 `NSWorkspace.shared.frontmostApplication`。
   - 计算目标坐标并展示 `440 × 500pt` 面板，监听 `Esc`、失焦点击外部等收起事件。
5. **`HistoryStore`**
   - 管理 SQLite 表与本地快照文件，执行哈希去重上浮，并在写入和定时检查时执行「未置顶最多 50 条 + 7 天过期」清理。
6. **`PasteService`**
   - 将选中条目的原始多通道数据（或仅纯文本）写回 `NSPasteboard.general`，隐藏面板并在短暂延迟后向原前台应用发送 `Cmd + V`。

---

## 4. 界面与交互规格

### 4.1 悬浮窗尺寸与定位策略
- **固定尺寸**：宽 `440pt` × 高 `500pt`（兼顾代码长句阅读、缩略图预览与桌面轻量感）。
- **三级定位优先级**：
  1. **输入光标跟随（首选）**：通过 `AXUIElementCopyAttributeValue` 获取系统焦点元素的 `kAXSelectedTextRangeAttribute` 与 `kAXBoundsForRangeParameterizedAttribute`，将面板定位于光标正下方 `8pt` 处。
  2. **鼠标指针回退（次选）**：当目标应用未实现标准 Accessibility 光标边界（部分自绘 UI / Canvas 应用）或尚未开启辅助功能权限时，自动回退至 `NSEvent.mouseLocation` 附近弹出。
  3. **屏幕边缘自适应**：检测当前所在显示器 `NSScreen.visibleFrame`，若右侧或底部超出屏幕可视区域，自动向左或向上翻转/平移，确保面板完整可见。

### 4.2 列表卡片展示形态
置顶条目固定排在列表最上方（带图钉高亮标识），其余按最新复制时间倒序排列：

- **纯文本（`text`）**：展示去除首尾多余空白后的最多 3 行文本摘要，底部角标显示字符数与相对时间（如 `128 字符 · 3 分钟前`）。
- **纯图片（`image`）**：展示自适应裁剪缩略图（高度上限 `72pt`），角标显示图片像素尺寸（如 `1440 × 900 · 刚刚`）。
- **图文混排（`mixed`）**：左侧展示 2~3 行文字摘要，右侧展示首张图片缩略图（`56 × 56pt`），附带 `图文` 标签与相对时间。

### 4.3 快捷键与鼠标交互
| 操作 | 触发方式 | 行为说明 |
| :--- | :--- | :--- |
| 呼出 / 收起面板 | `Option + V` | 打开悬浮窗并聚焦搜索框；已打开时再次按下则收起 |
| 实时搜索过滤 | 直接输入字符 | 按 `plainText` 实时不区分大小写模糊匹配（匹配纯文本与图文混排文字） |
| 上下移动选中项 | `↑` / `↓` | 在当前过滤结果列表中循环或顺移高亮条目 |
| 原样完整粘贴 | `Enter` 或 鼠标单击条目 | 还原全部原始格式（含图文混排、富文本或原图）并直接粘贴 |
| 纯文本粘贴 | `Shift + Enter` | 仅提取该条记录中的 `plainText` 粘贴，剥离所有样式与图片 |
| 序号快速粘贴 | `Cmd + 1 ~ 9` | 直接原样粘贴当前列表第 1~9 条记录 |
| 置顶 / 取消置顶 | `Cmd + P` 或 点击图钉按钮 | 切换该条记录的 `isPinned` 状态（置顶项不计入 50 条与 7 天淘汰） |
| 删除单条 | `Cmd + Delete` 或 点击删除按钮 | 删除该条元数据及磁盘上的快照与缩略图文件 |
| 清空历史 | 点击底栏「清空」按钮 | 清空所有未置顶记录，保留置顶项 |
| 取消收起 | `Esc` 或 点击面板外部区域 | 关闭悬浮窗，焦点无缝留在原窗口 |

---

## 5. 数据存储与淘汰策略

### 5.1 存储目录结构
所有数据保存在 `~/Library/Application Support/ClipV/` 下：
```text
~/Library/Application Support/ClipV/
├── history.sqlite3           # 轻量元数据与搜索索引库
├── Payloads/                 # <uuid>.clipv 原始多通道二进制快照（按需读取）
└── Thumbnails/               # <uuid>.png 列表预览缩略图（最大边长限制 320px）
```

### 5.2 SQLite 表结构（`history_items`）
| 字段名 | 类型 | 说明 |
| :--- | :--- | :--- |
| `id` | `TEXT PRIMARY KEY` | UUID 字符串 |
| `kind` | `TEXT NOT NULL` | `'text'` \| `'image'` \| `'mixed'` |
| `plain_text` | `TEXT` | 提取的纯文本内容（用于列表预览、全文搜索及 `Shift + Enter` 纯文本粘贴） |
| `image_width` | `INTEGER` | 图片像素宽（纯图片或图文混排首图，无则为 `NULL`） |
| `image_height` | `INTEGER` | 图片像素高 |
| `thumbnail_file` | `TEXT` | `Thumbnails/` 下的相对文件名（无图则为 `NULL`） |
| `payload_file` | `TEXT NOT NULL` | `Payloads/` 下的多格式快照文件名 |
| `payload_size` | `INTEGER NOT NULL` | 快照字节大小 |
| `source_bundle_id` | `TEXT` | 复制时的前台应用 Bundle ID（便于后续排查兼容性） |
| `content_hash` | `TEXT NOT NULL` | 基于标准化内容计算的 SHA-256 哈希，用于去重 |
| `is_pinned` | `INTEGER NOT NULL` | `0` 普通记录 / `1` 置顶记录 |
| `created_at` | `REAL NOT NULL` | Unix 时间戳（秒），重复复制时刷新为最新时间 |

索引：`CREATE INDEX idx_history_sort ON history_items(is_pinned DESC, created_at DESC);` 及 `CREATE UNIQUE INDEX idx_content_hash ON history_items(content_hash);`。

### 5.3 多通道快照格式与内容识别规则
1. **多通道捕获**：遍历 `NSPasteboard.general.pasteboardItems`，将每个 `NSPasteboardItem` 中所有可用 `NSPasteboard.PasteboardType` 的 `(typeRawValue, Data)` 序列化为 `ClipVPayload`（`Codable` 二进制 plist / JSON 封装）存入 `Payloads/<id>.clipv`。
2. **类型判定（`text` / `image` / `mixed`）**：
   - 提取纯文本（`public.utf8-plain-text` / `public.string`）与图像数据（直接图片通道 `public.png` / `public.tiff`，或 `com.apple.flat-rtfd` 附件、`public.html` 内嵌图标记）。
   - 若同时存在有效文本内容与图片附件/多模态表示（且文本并非单纯图片文件名或 Data URL），标记为 `mixed`，并从图片通道或 RTFD 附件提取首张图片生成缩略图。
   - 若仅有图片数据（或附带文本仅为 Finder 图片文件名），标记为 `image`。
   - 其余包含非空文本的条目，标记为 `text`。
3. **去重上浮**：当新捕获内容的 `content_hash` 已存在时，直接更新已有记录的 `created_at`（及必要时更新最新快照），使其自动浮到未置顶列表第一位，不产生重复垃圾项。

### 5.4 自动淘汰策略（50 条 + 7 天双重限制）
每次新增记录后及应用每小时定时巡检时执行清理（仅针对 `is_pinned = 0` 的未置顶记录）：
1. **过期清理**：删除 `created_at < now - 7 * 86400` 的所有未置顶记录。
2. **条数裁剪**：统计剩余未置顶记录数，若 `> 50`，按 `created_at DESC` 保留前 50 条，删除第 51 条起的所有旧记录。
3. **文件同步回收**：从数据库删除记录的同时，异步清理对应的 `Payloads/<id>.clipv` 与 `Thumbnails/<id>.png` 文件；应用启动时额外做一次孤儿文件扫描清理。

---

## 6. 粘贴时序、隐私防护与异常兜底

### 6.1 无感直接粘贴时序
1. 用户按下 `Option + V`：记录当前活跃应用 `targetApp`；`NSPanel` 以 `.nonactivatingPanel` 方式弹出，目标输入框焦点保持不变。
2. 用户选中某条记录按下 `Enter`（或 `Shift + Enter`）：
   - `ClipboardMonitor` 记录即将写入的预期 `changeCount`（以及附加自定义内部标记类型 `app.clipv.internal-restore`），防止把回写动作重复采集。
   - `PasteService` 调用 `pasteboard.clearContents()`：
     - 普通粘贴：按保存的 `ClipVPayload` 逐个重建 `NSPasteboardItem` 并 `writeObjects`，100% 恢复复制时的多通道数据。
     - 纯文本粘贴（`Shift + Enter`）：仅写入 `plain_text`（`public.utf8-plain-text`）。
   - 立即隐藏 `NSPanel`，若焦点发生偏移则校验激活 `targetApp`。
   - 延迟 `25ms` 后，若 `AXIsProcessTrusted()` 为真，通过 `CGEvent(keyboardEventSource: nil, virtualKey: 0x09, keyDown: true/false)` 附加 `.maskCommand` 发送虚拟 `Cmd + V`。

### 6.2 隐私与边界保护
- **密码管理器与敏感内容过滤**：遵循 [nspasteboard.org](http://nspasteboard.org/) 规范，只要剪贴板中包含以下任一 UTI 类型即直接忽略不记录：
  - `org.nspasteboard.ConcealedType`（1Password、Bitwarden、Keychain 等密码条目）
  - `org.nspasteboard.TransientType`（临时转换剪贴板工具生成的中间数据）
  - `org.nspasteboard.AutoGeneratedType`
- **Finder 文件复制过滤**：若剪贴板包含 `public.file-url` 且不属于复制图片实体内容（例如在 Finder 中选中压缩包、视频、文件夹按 `Cmd + C`），第一版直接跳过，防止大文件撑爆缓存。
- **超大单条保护**：单次剪贴板所有通道总体积超过 `50MB` 时：
  - 若含图片/文本，仅降级保存压缩后的 PNG/纯文本，丢弃超大原始通道（如未压缩巨型 TIFF）；若降级后仍超限则跳过记录。
- **手动暂停开关**：菜单栏提供「暂停记录剪贴板」一键切换，菜单栏图标同步显示暂停角标状态。

### 6.3 权限缺失平滑降级
当用户首次打开应用、尚未在「系统设置 → 隐私与安全性 → 辅助功能」中勾选 `ClipV.app` 时：
- **定位降级**：`CaretLocator` 自动使用鼠标指针坐标定位悬浮窗，功能不中断。
- **粘贴降级**：选中条目后依然将完整内容写回系统剪贴板，并在面板顶部/提示条展示引导：「未开启辅助功能权限：内容已写回剪贴板，可按 `⌘V` 粘贴，或点击此处一键前往授权」。授权生效后无需重启，立即恢复光标跟随与自动粘贴。

---

## 7. 源码结构与构建交付规划

工程使用 Swift Package Manager 组织源码，配合轻量打包脚本直接产出签名（Ad-hoc 本地签名，确保 macOS 辅助功能权限绑定稳定）的标准 `ClipV.app`：

```text
.
├── Package.swift
├── Info.plist                        # LSUIElement=true、Bundle ID、版本与权限说明
├── scripts/
│   └── build-app.sh                  # 编译 Release 二进制、组装 ClipV.app Bundle 并执行 codesign
├── Sources/ClipV/
│   ├── App/
│   │   ├── ClipVApp.swift            # 入口与 AppDelegate
│   │   └── PermissionsManager.swift  # AXIsProcessTrusted 检查与跳转引导
│   ├── Core/
│   │   ├── ClipboardMonitor.swift    # 剪贴板轮询、隐私过滤与多通道提取
│   │   ├── HistoryStore.swift        # SQLite + Payload/Thumbnail 文件管理与淘汰清理
│   │   ├── HotkeyService.swift       # Carbon Option + V 全局热键
│   │   ├── CaretLocator.swift        # AX 光标定位 + 鼠标回退 + 屏幕防溢出
│   │   └── PasteService.swift        # 多通道回写与 CGEvent Cmd + V 发送
│   ├── Models/
│   │   └── HistoryItem.swift         # 数据模型与 ClipVPayload 序列化结构
│   └── UI/
│       ├── FloatingPanel.swift       # Non-activating NSPanel 与键盘按键拦截控制器
│       ├── HistoryPanelView.swift    # 440x500 主面板（搜索栏 + 列表 + 底栏提示）
│       ├── HistoryRowView.swift      # 文本 / 图片 / 图文混排卡片视图
│       └── MenuBarMenu.swift         # 右上角菜单栏下拉菜单
└── Tests/ClipVTests/                 # 核心去重、50条/7天淘汰、类型识别等逻辑验证
```
