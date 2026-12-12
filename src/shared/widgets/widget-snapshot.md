# Minis 桌面小组件：两端共享规范 v1

两端 worker 共同遵守。实施时放入仓库 `src/shared/widgets/widget-snapshot.md`。
背景与证据见 `PLAN.md`（同目录）。

## 1. 组件清单（共 3 个）
| id | 名称 | 内容 |
|---|---|---|
| `chats` | 对话 | 列表：最近 / 未完成 / 置顶；可选底栏（新对话、语音、拍照） |
| `usage` | 用量与余额 | Token 用量（今日/本周/本月）或某 Provider 余额 |
| `quick` | 快捷入口 | 一排按钮：新对话 / 语音 / 拍照（至少 1 个） |

## 2. 分期
| 期 | 范围 |
|---|---|
| V1 | `chats`（仅「最近」+ 底栏）、`quick`、隐私开关、刷新框架 |
| V1.5 | `usage`（Token 用量 + 余额 + Provider 选择） |
| V2 | `chats` 增加「未完成」「置顶」「分组范围」；iOS 锁屏 accessory |
| V3 | 已撤销（负责人 2026-11-15 决定整体撤掉，两端都不做） |

## 3. 深链接（两端已有，直接复用）
- 打开会话：`minis://sessions/<id>`（iOS 规范写法；Android 解析 `minis://session/<id>`，`DeepLinkHandler.kt:124`，两种写法 iOS 都接受）。**Android 的 widget 用 `minis://session/<id>`，iOS 用 `minis://sessions/<id>`。**
- 新对话 `minis://action/new_chat`；语音 `minis://action/voice_chat`；拍照 `minis://action/camera_chat`。

## 4. 快照 JSON（字段两端一致）
```json
{
  "v": 1,
  "generatedAt": 1763125000000,
  "hideContent": false,
  "recent": [
    {"id":"…","title":"…","preview":"…","updatedAt":1763124900000,
     "pinned":false,"folderId":null,"icon":"health","running":false,"unread":false}
  ],
  "unfinished": [
    {"id":"…","title":"…","reason":"pending_ask","updatedAt":1763124000000}
  ],
  "usage": {
    "today": 12345, "week": 234567, "month": 1234567,
    "buckets7d": [100,200,0,300,400,500,600],
    "previous": {"today": 10000, "week": 250000, "month": null}
  },
  "quota": [
    {"providerId":"…","name":"DeepSeek","vendor":"deepSeek","plan":"…","percentUsed":0.42,
     "remainingText":"¥12.3","usedText":"…","partsText":"赠送 ¥0.00 · 充值 ¥12.30",
     "resetsAt":1763200000000,"capturedAt":1763124000000,
     "pools":[{"name":"7d","percentUsed":0.97,"remainingText":null,"totalText":null,"resetsAt":1763200000000}]}
  ]
}
```
规则：
- 时间一律毫秒时间戳。
- `recent` 最多 20 条；排除子会话（`parent_session_id` 非空）；顺序：纯按 `updatedAt` 倒序，置顶不优先（负责人 2026-11-14 决定，取代原先的「顺序同 App 首页」；Android 已按此实现，`pinned` 字段照常带出）。
- `preview` 沿用会话已有的单行预览（≤100 字）。`hideContent=true` 时 `preview` 写空字符串，标题照留（可再由全局开关决定是否也隐藏标题，隐藏时 `title` 写空）。
- `icon` 为会话 category 图标名，取 App 现有映射。
- `unfinished.reason`：`pending_ask` / `interrupted` / `error` / `scheduled_failed`（V2）。
- `usage` 只有 Token 数，不含费用。`today` / `week` / `month` 是滚动窗口（今日、最近 7 天、最近 30 天，含今天），与 App 用量页一致；选了某个 Provider 时全部只算该 Provider。
- `usage.previous`：紧邻的上一个同长度窗口的总量（昨天；再往前 7 天；再往前 30 天），用于「较上一周期」。某一项为 `null` 表示那个窗口没有被完整统计（例如「重新开始统计」的起点落在它里面或之后），此时不显示百分比。上一窗口为 0 或 `null` 一律显示「—」，不显示 ∞ / NaN。百分比按上一窗口为基数取整，超过 999% 显示「>999%」。
- 增减的颜色：上升下降都用次文字色，只有箭头用强调色；不用红绿，也不用琥珀/红（保留给余额警示）。
- `quota` 只列有余额数据的 Provider；不放任何凭证（账号标签即打码的密钥，也不放）；`percentUsed` 取 0 到 1，**上游没有给出总量或比例时为 `null`，不得推算**（例如 DeepSeek 只有余额：不画进度条）。
- `quota[].vendor`：厂商标识，决定图标。图标一律用 App 已有的系统图标加按厂商区分的底色，不用厂商商标图、不联网取图；不认识的用统一默认图标。
- `quota[].remainingText` / `usedText` / `partsText`：已按币种或单位格式化好的文字；`partsText` 是余额的构成（赠送、充值等），没有就省略。
- `quota[].pools`：除主数字所在的那一项之外的其他额度池或窗口，按最紧张（已用比例最高）在前；组件按尺寸取前 2~3 条。速率限制不列。重置时间已过的窗口不列。
- 余额阈值：已用 ≥80% 琥珀，≥95% 红；没有比例但上游判定用尽（如预付余额为 0）时主数字用红。
- Widget 永不发网络请求，只读快照。
- [FIX-261116-W] iOS 新增（Android 可忽略，旧字段不变）：`quota[].items` 是这个账号的**全部**可显示项（额度池，以及有窗口的池的每个窗口；主数字所在的那一项也在内），形状同 `pools[]`，按最紧张在前，最多 8 条；`pools[]` 与 `items[]` 的每一项多一个 `id`：额度池的标识去掉「厂商:账号」前缀（账号键是打码的凭证，不得写入），窗口再接 `/窗口id`，例如 `account/5h`、`fable/7d`，同一账号两次写快照 id 不变。用途：iOS 余额组件的设置项「显示项目」让用户自选显示哪几项——选中的第一项是主数字，其余是小行（Small 最多 3 行、Medium 最多 4 行，放不下的不画）；没选、或选中的项都不在了，按原来的自动规则显示。没有 `id` 的行（旧快照）不能被选。
- iOS 额外字段（Android 可忽略，读不到时按没有处理）：`usage.providers[].previous`（每个 Provider 自己的上一窗口，形状同 `usage.previous`，选了某个 Provider 时用它比较）；`quota[].amountLabel`（主数字是什么，如「余额」）、`quota[].parts`（`partsText` 的拆开形式 `[{label,text}]`，供两栏排版）、`quota[].exhausted`（上游判定用尽，主数字用红）；`quotaOthers`（`[{providerId,name,vendor}]`：已启用但没有余额数据的 Provider，选择器里列出并标「没有余额数据」，选中时显示名称和原因，不回退到别家的余额）。iOS 的 `previous` 各项总是数字：统计没有「重新开始」的起点，上一窗口没有用量即 0。

## 5. 隐私
- 主屏：显示标题 + 摘要。锁屏（iOS accessory）：默认只显示数量。
- 设置里加全局开关「小组件隐藏对话内容」，两端都做，默认关。
- iOS 快照文件写到 App Group `group.com.openminis.app`，**文件保护必须显式设为 `completeUntilFirstUserAuthentication`，禁用 `NSFileProtectionComplete`**。

## 6. 刷新
- 触发：新消息写入、回复结束、回前台、置顶/删除/重命名、设置变更。
- 去抖：Android 2 秒，iOS 5 秒。流式输出期间最多每 15 秒一次。
- 兜底：Android `updatePeriodMillis` 不依赖；iOS Timeline `.after(15 分钟)`。
- 不承诺 iOS 后台 30 秒内更新。

## 7. 视觉（与 App 一致，克制）
| 角色 | 浅色 | 深色 |
|---|---|---|
| 背景 | `#F2F2F7` | `#000000` |
| 卡片 | `#FFFFFF` | `#1C1C1E` |
| 卡片抬升 | `#F7F7FA` | `#2C2C2E` |
| 分隔线 | `#D1D1D6` | `#38383A` |
| 主文字 | `#000000` | `#FFFFFF` |
| 次文字 | `#993C3C43` | `#99EBEBF5` |
| 三级文字 | `#4D3C3C43` | `#4DEBEBF5` |
| 强调（Android） | `#528AD2` | `#6A94CE` |
| 强调（iOS） | 取 `AccentColor` 资源 | 同 |
| 警示（余额 ≥80%） | `#F9AB00` | 同 |
| 危险（余额 ≥95%） | `#FF3B30` | 同 |

- 圆角 12；组件外圆角用系统默认。
- 字号：标题 15 semibold、摘要 12、时间 11、大数字 34 semibold；sp/动态字体。
- 不用渐变、毛玻璃、投影、动画、插画、自定义字体。
- 会话图标沿用 App 类别图标与颜色。
- Android 12+ 跟随壁纸动态色（背景/卡片/文字/强调）；警示与危险色固定不跟随；11 及以下用上表。iOS 不适用。
- 所有文字不得截断标题；摘要在大字号降为 1 行。

## 8. 配置项
| 组件 | 配置 | 默认 |
|---|---|---|
| chats | 内容（最近/未完成/置顶）、分组范围、底栏开关、未完成范围 | 最近、全部、底栏开 |
| usage | 内容（用量/余额）、周期、Provider | 用量、今日、全部 |
| quick | 按钮集合 | 三个都开 |
- Android：配置 Activity（`ACTION_APPWIDGET_CONFIGURE`），12+ 用 `reconfigurable`。
- iOS 17+：`AppIntentConfiguration`；iOS 16 用默认，不为 16 开发配置。

## 9. 文案
- 全部语言覆盖（文案不到 10 条）；缺失回退英文。
- 需要的键：组件名、组件描述、空状态（「还没有对话，点＋开始」）、「更新于 N 分钟前」、底栏三个按钮、隐私开关名与说明。

## 10. 不做
V3（已撤销）的一切、徽章、价格估算、Windows 与 macOS、动画、数据库迁移。

## 11. 各端关键约束（已核实）
**Android**：RemoteViews + AppWidgetProvider + RemoteViewsService，不引入 Glance；minSdk 26、targetSdk 35；Room 当前版本 18，V1 不改表；读库用 `AppDatabase.getInstance`，新增限量窄列查询；清单无 `android:process`；排除子会话。
**iOS**：往现有 `AgentWidgetExtension`（`ios/AgentWidget/`，Deployment 16.2）的 `AgentWidgetBundle` 里加 Widget；不新增 target，不改 entitlements；主 App 写快照到 App Group；不迁移 `minis.db`；触发点用 `.sessionDidUpdate/.sessionDidCreate/.sessionAgentLoopDidEnd` 与进入前台。
