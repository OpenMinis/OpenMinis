# 用量统计口径规范（第一期 · 步骤 0）

> 这是 iOS、Android 用量统计的唯一口径锚点；Windows 以后也按它对齐。
> 配套文件放在同一目录：
> - `usage_test_vectors.json`：44 组向量，期望值都是手算的，每组的 `comment` 字段写了算式。
> - `check_vectors.py`：20 行、只用标准库的自洽校验。
>
> 设计背景见 `/tmp/usage_stats_design.md`（下文简称「设计文档」）。该设计文档原放在 `/tmp/`，已不在仓库里；正文里对它的引用（§、D 编号）保留为历史出处，不再追溯，口径以本规格和测试向量为准。用户已确认的口径不在这里重新讨论，这份文档只把它们写到可以照着实现的精度。
>
> 证据标记：
> - **【证实】**：读码确认（`文件:行`，路径相对 `src/`），或者官方文档原文。
> - **【推断】**：由代码或文档推出，没有真实响应样本。
> - **【未验证】**：依赖外部行为，没查到。
>
> 代码行号取自 2026-10-15 的 `v1.15` 工作区。

---

## 1. 内部字段和派生指标

### 1.1 五个内部字段（每次 LLM 请求一份）

| 字段 | 含义 | 约束 |
|---|---|---|
| `input` | 新鲜输入，**不含**缓存读和缓存写 | ≥ 0 |
| `cacheRead` | 缓存读取 | ≥ 0 |
| `cacheWrite` | 缓存写入（Anthropic 的 cache_creation） | ≥ 0 |
| `output` | 输出，**含** reasoning / thinking | ≥ 0 |
| `reasoning` | `output` 的子集，可为 null（未报告） | 0 ≤ reasoning ≤ output；**永远不加进任何总数** |

另外有两个元数据：
- `cacheReported: Bool?`：这次响应里是否**出现过**任何缓存字段（值为 0 也算出现）。null 表示旧数据，未知。
- `copied: Bool`：这一行是复制会话时复制过来的。

### 1.2 派生指标（所有累加一律用 64 位整数）

| 指标 | 公式 | 说明 |
|---|---|---|
| 总 token（主指标） | `input + cacheRead + cacheWrite + output` | |
| 不含缓存读取（次级指标） | `input + cacheWrite + output` | UI 文案就叫「不含缓存读取」 |
| 输入（含缓存） | `input + cacheRead + cacheWrite` | 命中率分母的来源 |
| 缓存命中率 | `hitNum / hitDen`：`hitNum = Σ cacheRead`，`hitDen = Σ (input + cacheRead + cacheWrite)`，两者都**只累加「缓存可报」的行**（§4.4） | `hitDen == 0` 时为 null，UI 显示「—」，**不是 0%**。确认报过缓存但没命中，结果是真的 0% |
| 命中率覆盖面 `cacheBasis` | `hitDen / Σ 所有行的(input + cacheRead + cacheWrite)` | 分母为 0 时为 null。设计文档规定：低于 5% 时隐藏命中率。这条是 UI 规则，向量不锁 |
| 推理 | `Σ reasoning`，只累加 `reasoning != null` 的行；没有这样的行就是 null | `reasoningComplete` = 范围内每一行 `output > 0` 的记录都报了 reasoning（没有 output>0 的行时为 false）。本期可以只存不显示 |
| 活跃天数 | 范围内，**总 token > 0** 的行落在多少个不同的本地自然日 | 全 0 的行不计 |
| 会话数 | 范围内，总 token > 0 的行涉及多少个不同的 `sessionId` | 全 0 的行不计 |
| 日历天数 `calendarDays` | 今日 = 1，7 天 = 7，30 天 = 30，全部 = 从第一条计入行的本地日到今天（含两端） | 全部范围没有数据时为 0 |
| 日均 | `总 token / calendarDays` | `calendarDays == 0` 时为 null。向量里四舍五入到 6 位小数 |

本期不计：请求数、费用，以及后台调用（标题生成、压缩、缓存保活、语音纠错）。这些后台调用本来就不写 `messages.token_usage`（设计文档 §2.7【证实】），所以统计层不需要专门排除，只在页脚说明。

---

## 2. 各 provider 原始字段 → 五字段

### 2.1 映射表（目标口径）

记号：`P(x)` 表示 key `x` 出现，且值是合法数字（§4.2）。缺失的字段在单个 chunk 里是 null，参与 §3 的合并。

| 协议 / provider | input（新鲜） | cacheRead | cacheWrite | output | reasoning | 原始输入含缓存吗 |
|---|---|---|---|---|---|---|
| **Anthropic Messages**（官方，以及 Anthropic 协议的中转） | `input_tokens` 原样 | `cache_read_input_tokens` | `cache_creation_input_tokens` | `output_tokens`（已含 thinking） | null（不单独报） | **不含**【证实】 |
| **OpenAI Chat Completions**（OpenAI 官方、xAI、Copilot，以及 OpenAI 兼容中转） | 见下面的减法规则 | max(`prompt_tokens_details.cached_tokens`, `prompt_cache_hit_tokens`, 顶层 `cached_tokens`)，只取出现的那几个 | max(`prompt_tokens_details.cache_write_tokens`, `prompt_tokens_details.cache_creation_input_tokens`)，只取出现的 | `completion_tokens`（已含推理） | `completion_tokens_details.reasoning_tokens` | `prompt_tokens` **含**缓存【证实】 |
| **DeepSeek**（OpenAI 兼容） | 同上 | `prompt_cache_hit_tokens`（同上 max） | 无 | 同上 | 同上 | 含【证实：代码注释和两端实现】 |
| **Kimi / Moonshot**（OpenAI 兼容） | 同上 | 顶层 `cached_tokens`（同上 max） | 无 | 同上 | 同上 | 含【未验证：这个字段的形态，两端现在都不读】 |
| **OpenRouter**（OpenAI 兼容） | 同上 | `prompt_tokens_details.cached_tokens` | `prompt_tokens_details.cache_write_tokens` | `completion_tokens` | `completion_tokens_details.reasoning_tokens` | 含读【证实：官方文档】；**含写**【推断，见 §2.3】 |
| **OpenAI Responses / Codex** | `input_tokens − input_tokens_details.cached_tokens`（负数时不减） | `input_tokens_details.cached_tokens` | 无 | `output_tokens`（已含推理） | `output_tokens_details.reasoning_tokens` | **含**【证实】 |
| **Gemini**（含 Gemini 协议的中转） | `max(0, promptTokenCount − cachedContentTokenCount)` | `cachedContentTokenCount` | 无 | `candidatesTokenCount + thoughtsTokenCount` | `thoughtsTokenCount` | **含**【证实】 |

**OpenAI Chat 系的减法规则**（读取 `prompt = prompt_tokens`、`cr`、`cw` 之后）：
1. `prompt − cr − cw ≥ 0` → input = 这个值。
2. 否则 `prompt − cr ≥ 0` → input = `prompt − cr`。这时认为 cw 没有包含在 prompt 里。
3. 否则 → input = `prompt`。认为缓存是单独报的，这是两端现有的「不减成负数」守卫。
4. 没有任何缓存 key → input = `prompt`，`cacheReported = false`。

**cacheReported**：响应里出现了这一行列出的**任意一个**缓存 key（值为 0 也算）就是 true。Anthropic 官方的 `message_start` 总是带两个缓存 key，所以官方 Anthropic 的行都是 true，没命中时显示的是真实的 0%。

### 2.2 现状和证据（两端逐项）

| 项 | iOS | Android | 与目标口径的差异 |
|---|---|---|---|
| Anthropic 解析 | `Providers/Anthropic/AnthropicProvider.swift:746-755` 的 `toLLMUsage`，缺 input 时当 0；流式在 `:369-378`，Agent 路径在 `AnthropicAgentProvider.swift:379-407` | `provider/anthropic/AnthropicProvider.kt:1213-1222` 的 `parseUsage`，`optInt`，缓存用 `takeIf { it > 0 }`；流式在 `:230-234` 和 `:284-287` | Android 分不清「缺」和「0」【证实】 |
| OpenAI Chat | Agent 路径 `OpenAI/OpenAIAgentProvider.swift:358-380`：`cached_tokens ?? prompt_cache_hit_tokens`（**出现的 0 也算命中**），读 `cache_creation_input_tokens`，**不从 input 里减** cw；非 Agent 路径 `OpenAIProvider.swift:1619-1636` 不读 cw | `provider/openai/OpenAIProvider.kt:3082-3108`：`cached_tokens.takeIf{>0} ?: prompt_cache_hit_tokens.takeIf{>0}`，**不读** cw | ① `cached_tokens: 0` 和 `prompt_cache_hit_tokens > 0` 同时出现时两端结果不同（向量 P15）；② cw 两端不一致；③ 顶层 `cached_tokens`、OpenRouter 的 `cache_write_tokens` 两端都不读【证实】 |
| OpenAI Responses | `OpenAIAgentProvider.swift:1043-1067`、`OpenAIProvider.swift:1639-1650` | `OpenAIProvider.kt:4100-4121` | 一致【证实】 |
| Gemini | `Gemini/GeminiProvider.swift:569-584`（clamp 到 0，缓存为 0 当作缺失） | `provider/gemini/GeminiProvider.kt:632-652`（同上） | 一致【证实】 |
| reasoning | 内存里有，不落库（`Agent/Chat/ChatModels.swift:456-459`） | 内存里有，不落库（`data/model/LLMUsage.kt:17-22`）；只解析 Chat Completions 的 | Gemini 的 thoughts、Responses 的 reasoning 两端都没进 `reasoningTokens`【证实】 |
| 数值类型 | `Int`（64 位） | `LLMUsage` 的字段是 `Int`（**32 位**）；落库字符串和统计页的 `optLong` 是 64 位 | 单次请求超过 2^31−1 在 Android 解析层会溢出。现实中不会出现，但聚合必须用 Long（向量 R20）【证实】 |

### 2.3 我是怎么确认「输入是否含缓存」的

- **Anthropic 不含**：两端代码都把 `input_tokens` 原样当新鲜输入；GH#384 注释也说 OpenAI 和 Anthropic 从第一块起就报缓存，input 从不缩小（`ChatModels.swift:478-482`）【证实】。官方文档的例子：`message_start` 里 `input_tokens: 2679, cache_creation_input_tokens: 0, cache_read_input_tokens: 0`【证实：platform.claude.com streaming 文档】。
- **OpenAI Chat / Responses、DeepSeek 含**：两端都减掉，注释里有实测数字（DeepSeek 实际 99% 命中被显示成 ~48%；Responses 实测 9817/7680，显示 43.9%，实际 78.2%）（`OpenAIProvider.kt:3091-3097`、`OpenAIAgentProvider.swift:1046-1056`）【证实】。
- **Gemini 含**：GH#384 的原始数据 49016 = 3990 + 45026（`GeminiProvider.kt:578`、`ChatModels.swift:469-477`）【证实】。
- **OpenRouter**：
  - 官方文档字段名是 `prompt_tokens_details.cached_tokens` 和 `cache_write_tokens`，`completion_tokens_details.reasoning_tokens`【证实：openrouter.ai usage-accounting 文档】。
  - 文档没有明说 `prompt_tokens` 含不含这两项。示例里 `total_tokens = prompt_tokens + completion_tokens`，而 `cache_write_tokens` 是 100、`prompt_tokens` 是 194，看起来写入是含在 prompt 里的。这是【推断】，所以规则里才有第 2 步回退（向量 P09、P14）。
- **Kimi 顶层 `cached_tokens`**：【未验证】，沿用设计文档里的说法，需要一个真实响应样本。

### 2.4 负数守卫不统一（保留现状，待拍板）

- OpenAI 系在缓存大于输入时**保留 prompt**（不减）。
- Gemini 在同样情况下 **clamp 到 0**。

两端在同一个协议上的做法一致，只是不同协议之间不同。本期**保留现状**（向量 P11），避免无谓的行为变化；要不要统一，列在报告的拍板项里。

---

## 3. 流式合并规则（一次请求内多个 usage chunk）

### 3.1 规则

1. 每个 chunk 先按 §2 规范化成五字段，**缺失的字段为 null**。
2. 合并状态从全 null 开始，对每个 chunk `c` 依次处理：
   ```
   newly = c.cacheRead != null && c.cacheRead > (state.cacheRead ?? 0)     // GH#384
   if c.input != null:
       state.input = newly ? c.input : max(state.input ?? 0, c.input)
   for f in [cacheRead, cacheWrite, output, reasoning]:
       if c.f != null: state.f = max(state.f ?? 0, c.f)
   state.cacheReported ||= c 里出现过缓存 key
   ```
3. 结束时 null 变 0；reasoning 保持 null。

### 3.2 为什么「出现才更新，出现取 max」

- Anthropic 官方文档：`message_delta` 里 usage 的 token 数是**累计值**（"The token counts shown in the usage field of the message_delta event are cumulative"）【证实】。所以只要字段出现，后一个值不会比前一个小，取 max 和覆盖的结果相同。
- 官方示例里 `message_delta` 有两种形态：
  - 只带 `output_tokens`（向量 P02）；
  - 带全部字段，而且 server tool 让 input 从 2679 增长到 10682（向量 P03）。
  - 两种都只有「缺字段不动」才能正确处理【证实】。
- 中转站可能在 delta 里填 `input_tokens: 0` 这样的占位。这时覆盖会丢数，取 max 不会（向量 P13）【推断：没有拿到真实中转样本】。
- 很多 OpenAI 兼容服务每个 chunk 都重复累计 usage（DeepSeek V4 Flash，`ChatModels.swift:462-468`），所以不能求和，只能取 max（向量 P12）【证实】。
- **GH#384 例外**：缓存在最后一块才出现时，那块的 input 是同一个 prompt 的另一种拆分，必须**取代**，不能取 max（向量 P06、P12）【证实】。

### 3.3 风险

- 如果某个 provider 合法地**减小**某个计数（不是 GH#384 那种缓存晚到），取 max 会偏高。目前没发现这样的 provider【推断】。
- `newly` 只看 cacheRead。如果有 provider 晚报的是 cacheWrite，input 会被重复计算。目前没有样本【推断】。

### 3.4 两端现状（都需要改）

- **Android**：`ChatViewModel.kt:11835` 的 `lastUsage = chunk.usage` 是**整份替换**。P02 的结果会变成 input 0、缓存 0【证实】。
- **iOS**：`ChatModels.swift:461-492` 的 `TokenUsage.add`：
  - input 和 output 取 max，这部分是对的；
  - 但 `cacheCreationTokens` 和 `cacheReadTokens` **每次覆盖**，delta 里没有缓存时会被清零（P02 的缓存会丢）；
  - `nil` 当 0 处理，分不清缺失和 0【证实】。
- 两端都要做的：`parseUsage` 要能区分缺失和 0（Android 用 `has(key)`，iOS 用可选值），然后按 §3.1 合并。

---

## 4. 存储 JSON（`messages.token_usage`）的读写

### 4.1 写入（新行）

键名沿用现有的 camelCase，**只增不改**：
`inputTokens, outputTokens, cacheCreationTokens, cacheReadTokens, latestContextTokens, …` 后面追加：

| 新键 | 类型 | 何时写 |
|---|---|---|
| `reasoningTokens` | Int | 有报告时才写，否则省略 |
| `cacheReported` | Bool | **总是写**（true / false），由解析器给出 |
| `copied` | Bool | 只有复制会话时写 `true`（§5） |
| `scope` | `"request"` | iOS 改成每次请求落库后写（设计文档 §2.5）；本期向量不锁 |

- 没有拿到 usage 的请求**不写**这一列（NULL）。iOS 现在会写全 0，要改（设计文档 D3）。
- 旧版本读到新 JSON 不会出错：
  - iOS `StoredTokenUsage` 是 Codable，会忽略未知键（`Agent/Chat/ChatStoreModels.swift:372-392`）【证实】；
  - Android 用 `opt*`【证实】。

### 4.2 读取：宽松解析 `parseStoredUsage(text) → Row?`

1. 列为 NULL 或空字符串 → **不是 usage 行**，不参与任何统计（计为 `skipped.noUsage`）。
2. JSON 解析失败，或顶层不是对象（`[1,2]`、`null`）→ **无效行**，跳过（计为 `skipped.invalid`）。`{}` 是合法的全 0 行。
3. 取字段：
   - **新键优先**：`cacheReadTokens` 出现就用它，否则用旧键 `cacheReadInputTokens`；`cacheCreationTokens` 和 `cacheCreationInputTokens` 同理。缺失为 0。
   - 新键出现但值不合法时就是 0，**不再回退**到旧键。
4. **数字规则**：只接受 JSON number。
   - 小数向 0 截断（12.7 → 12）；
   - 负数 → 0；
   - 大于 `2^53 − 1` → 0；
   - 字符串、布尔、null、对象 → 0。
   - 实现提醒：
     - Android 的 `optLong("x")` 会把字符串 `"300"` 解析成 300，要先判断 `opt(x) is Number`。
     - iOS 用 `JSONSerialization` 时，`true` 的 `NSNumber.int64Value` 是 1，要先排除 `CFBoolean`。
     - `1e20` 必须先按 double 比较范围，再转整数，不能先转 Long。
5. `reasoningTokens` 出现时按数字规则取值，再截到 `≤ output`；不出现就是 null。
6. `cacheReported`、`copied` 只认 JSON `true` 和 `false`。其它值（`"yes"`、`1`）：cacheReported 当作 null，copied 当作 false。

向量：S01、S02，以及 R21（在报告层面的效果）。

现状：
- iOS 缺任何一个核心键就整行解码失败，被跳过（`ChatStore+UsageStats.swift`，设计文档 §1.1）【证实，引自设计文档】。
- Android 是宽松的，兼容旧键（`ui/settings/UsageStatsScreen.kt:174-179`）【证实】。
- **iOS 要改成手写 `init(from:)`**，或者单独写一个解析函数。

### 4.3 「全 0 行」

四个字段都是 0 的合法行（iOS 现在没拿到 usage 时会写这种）要计入总量（加 0，不影响），但**不计入**活跃天数和会话数。

### 4.4 缓存「可报」判定（命中率用）

一行是「缓存可报」行，当且仅当满足下面任意一条：
1. `cacheReported == true`；或者
2. `cacheRead + cacheWrite > 0`（即使 `cacheReported` 写的是 false，有数就算）；或者
3. `cacheReported == null`（旧数据），并且它所在的 **cohort** 在**本次查询范围内**（已经扣除复制行和无效行）至少有一行 `cacheRead + cacheWrite > 0`。

- cohort 的键是 `(解析后的 providerType, modelKey(model))`，和当前视图、是否精确 ID 模式**无关**。
- `cacheReported == false` 并且没有缓存数的行，永远不可报。

一个组（或总览）的 `hitNum` 和 `hitDen` 只累加组内的可报行。

**已知误判**（设计文档 §2.3）：旧数据里「报了缓存但从没命中」的组会被当成「不报」，显示「—」而不是 0%。显示「—」比给错数字好，接受。新数据有了 `cacheReported` 以后就没有这个问题。

向量：R02（全不报 → —）、R03（true 但 0 → 0%；false → —）、R04（cohort 推断，分母包含 0 行，0.5 而不是 0.8）、R21。

---

## 5. 复制会话：`copied` 标记

- **写**：复制会话（iOS `Agent/Session/SessionForkManager.swift:49,109`；Android `data/SessionForkManager.kt:102`、`ui/sessions/SessionListViewModel.kt:1086`）复制 `tokenUsage` 时，往 JSON 里加 `"copied":true`，其它键原样保留【证实：这几处现在原样复制】。
- **读**：
  - 全局统计页跳过 `copied == true` 的行，计入 `skipped.copied`。
  - 跳过发生在一切统计之前，所以 ALL 范围的起点、cohort、活跃天数都看不到这些行（向量 R05、R17）。
- **单会话 Sheet** 照常显示复制来的用量。这是那个会话的上下文历史，不属于全局重复计数。
- 历史上已经复制的行没有标记，**无法识别**，接受。
- 复制出来的会话**再复制**：标记跟着 JSON 一起复制过去，仍然是 true，这正是我们要的。

---

## 6. 模型名规范化 `modelKey`

### 6.1 算法（合并模式）

```
modelKey(id):
  s = trim(id).lowercased()                       // 只去 ASCII 空白
  s = s 中最后一个 '/' 之后的部分（没有 '/' 就不变）
  若 s 匹配 ^[a-z]{2,3}:  且冒号后面匹配 [a-z][a-z0-9.]*-
      → 去掉这个前缀                                // cn:deepseek-v4-pro → deepseek-v4-pro
  去掉一个结尾的日期快照，按顺序尝试（只去一次）：
      -20\d{6}$            (-20250929)
      -20\d\d-\d\d-\d\d$   (-2024-08-06)
      @20\d{6}$            (@20250929，Vertex)
      -MMDD$，其中 MM ∈ 01..12、DD ∈ 01..31   (-0613、-0709)
  去掉结尾的 -latest
  把数字和数字之间的 '.' 换成 '-'                    // 4.5 → 4-5
  return s
```

- 正则版本在 `check_vectors.py` 的第 2 行，两端实现时要和它逐条对照。
- 「去日期」放在「去 -latest」前面。真实 ID 里两者不会同时出现。
- **精确 ID 模式**：key = `trim(id)`，保留大小写。
- **模型取值**：`COALESCE(message.modelId, session.modelId)`（沿用 T-token-attribution-snapshot）。都为空时 key 是 `""`，归入「模型未知」组，这个组固定排在最后。

### 6.2 例子（完整 37 条见向量 M01）

| 输入 | modelKey | 说明 |
|---|---|---|
| `anthropic/claude-sonnet-4.5` | `claude-sonnet-4-5` | 路由前缀，点号 |
| `claude-sonnet-4-5-20250929` | `claude-sonnet-4-5` | 8 位日期 |
| `  Claude-Sonnet-4-5  ` | `claude-sonnet-4-5` | 空白、大小写；精确模式下是 `Claude-Sonnet-4-5` |
| `claude-sonnet-4-5@20250929` | `claude-sonnet-4-5` | Vertex 快照 |
| `claude-3-5-sonnet-latest` | `claude-3-5-sonnet` | -latest |
| `cn:deepseek-v4-pro` | `deepseek-v4-pro` | 渠道前缀（GH#438 样本） |
| `gpt-4o-2024-08-06` / `gpt-4o-2024-05-13` | `gpt-4o` | 两个快照合并，展开后能看到原始 ID |
| `gpt-4-0613` | `gpt-4` | MMDD |
| `models/gemini-2.5-pro` | `gemini-2-5-pro` | |
| `accounts/fireworks/models/llama-v3p1-70b-instruct` | `llama-v3p1-70b-instruct` | 多级路径 |
| `o3-2025-04-16` | `o3` | |
| `x-ai/grok-4-0709` | `grok-4` | |
| `kimi-k2-0711` | `kimi-k2` | MMDD 合法 |
| `glm-4.6` | `glm-4-6` | |
| **反例：不合并** | | |
| `deepseek/deepseek-r1:free` | `deepseek-r1:free` | `:free` 不去，和 `deepseek-r1` 分开 |
| `claude-3.5-sonnet:beta` | `claude-3-5-sonnet:beta` | `:beta` 不去 |
| `gemini-2.5-pro-preview` | `gemini-2-5-pro-preview` | preview 不去 |
| `gemini-2.5-flash-preview-05-20` | `gemini-2-5-flash-preview-05-20` | `-05-20` 不是规则里的日期形态 |
| `gemini-2.5-flash` / `gemini-2.5-flash-lite` | 各自独立 | flash、lite 不去 |
| `claude-sonnet-4-5-thinking` | 原样 | thinking 不去 |
| `gpt-4o-mini` | 原样 | mini 不去 |
| `deepseek-chat` / `deepseek-v3` | 各自独立 | 不做别名映射 |
| `kimi-k2-0905-preview` | 原样 | 日期不在结尾 |
| `mistral-large-2411` | 原样 | 24 不是合法月份（YYMM 版本号不去） |
| `qwen3-235b-a22b-instruct-2507` | 原样 | 同上 |
| `gemini-1.5-pro-002` | `gemini-1-5-pro-002` | `-002` 是版本号，不去 |
| `qwq:32b` | 原样 | Ollama 标签：冒号后以数字开头，不当前缀 |
| `phi:latest` | 原样 | 冒号后没有 `-`，不当前缀；也不是 `-latest` |
| `llama3.1:8b` | `llama3-1:8b` | 前缀超过 3 个字母 |
| **已知局限：故意不处理** | | |
| `openai:gpt-4o` | 原样 | 6 个字母的前缀不去，避免误伤 |
| `anthropic.claude-3-5-sonnet-20241022-v2:0` | 原样 | Bedrock 的格式不处理 |

### 6.3 组标签和原始 ID

- **组标签**：取组内 `at` 最大的那一行的 `modelDisplayName`（trim 后非空）；没有就用那一行的原始 `modelId`（trim 后）；还没有就是「模型未知」。`at` 相同时取记录顺序靠后的一行。
  - 设计文档原先写的是「回退到规范化的 key」。我改成回退到原始 ID，因为 `claude-sonnet-4-5` 这种 key 不适合直接给人看。
- **`rawIds`**：组内所有 trim 后的原始 ID，去重，按 Unicode 码点升序排列。

---

## 7. 时间分桶

### 7.1 输入

- `now`：注入，便于测试。
- `zone`：查询时的设备 IANA 时区。存储里不记时区。
- 时间戳：
  - Android 的 `created_at` 是 Long 毫秒；
  - iOS 的是 REAL 秒，读取时 `round(sec × 1000)`；
  - 向量里统一用带偏移的 ISO-8601，转成 epoch ms 后比较。

### 7.2 范围（左闭右开，边界都是**本地 00:00**）

| range | start | end |
|---|---|---|
| TODAY | 今天 00:00 | 明天 00:00 |
| LAST_7_DAYS | 今天往前推 6 个日历日的 00:00 | 明天 00:00 |
| LAST_30_DAYS | 今天往前推 29 个日历日的 00:00 | 明天 00:00 |
| ALL | 第一条**计入行**（已跳过复制行和无效行）所在本地日的 00:00 | 明天 00:00 |

- end 用「明天 00:00」而不是 `now`：今天晚于 `now` 的行（时钟稍快的设备同步过来的）也算今天（向量 R11）；明天及以后的行不计。
- **日期运算一律用日历 API**：
  - iOS `Calendar.date(byAdding: .day)` / `startOfDay`；
  - Android `java.time.ZonedDateTime` / `LocalDate.atStartOfDay(zone)`，minSdk 26 可用。
  - **禁止 `start + n × 86400`**（向量 R14）。
- 本地时间如果因为 DST 不存在 00:00（有的时区在午夜切换），取当天第一个存在的时刻。`atStartOfDay` 和 `startOfDay` 本来就是这样处理的【推断：向量里没有这样的时区】。

### 7.3 柱子

| range | 粒度 | 个数 |
|---|---|---|
| TODAY | 本地小时，从 00:00 起按本地时钟逐小时生成 | 通常 24；春季跳时 23，秋季回拨 25（R12、R13） |
| 7 天 / 30 天 | 本地日 | 7 / 30 |
| ALL | `calendarDays ≤ 60` → 日；否则按周算，周数 ≤ 26 → 周；否则 → 月 | 见 R16、R18、R19 |

- 小时桶由 `ZonedDateTime` 逐小时加 1 生成，或者用 `Calendar.nextDate(matching: minute=0)`：
  - 秋季回拨那天有两个「01:00」桶，偏移不同（-04:00 和 -05:00），**不能按本地小时标签分组**（R13）；
  - 春季跳时那天 02:00 不存在，01:00 的下一个桶是 03:00（R12）。
- **周**：
  - 周首日在向量里固定为周一（`options.firstWeekday`），实现时跟随系统设置；
  - 第一个桶从第一条行所在那一周的周首日开始，最后一个桶到今天所在那一周的结束；
  - 桶是完整的周，可能早于 `range.start`、晚于 `range.end`。
- **月**：第一个桶从第一条行所在月的 1 日开始，到下个月 1 日结束，依此类推。
- **空数据**：
  - 固定范围（今日、7 天、30 天）照常给出全部空桶（R15、R26）。
  - ALL 没有计入行时：`range = null`，series 为空，`calendarDays = 0`，日均为 null（R17）。

### 7.4 跨午夜和时区变化

- 页面在前台时，日期或时区变化要重新查询：
  - iOS 监听 `NSCalendarDayChanged` 和 `NSSystemTimeZoneDidChange`；
  - Android 监听 `ACTION_DATE_CHANGED` 和 `ACTION_TIMEZONE_CHANGED`，或者在 `ON_RESUME` 时比较日期。
- 旅行换了时区，历史柱子会按新时区重排（R25 和 R26 是同一行、同一个 `now`，换时区后结果不同）。这是预期行为。

---

## 8. 分组

### 8.1 服务商类型的解析（provider 视图的 key，也是 cohort 的一半）

1. 快照的 `providerType`，trim 后非空就用它。空字符串、纯空白当作 null（Android 存在空字符串快照，设计文档 §3.2 引 `ChatViewModel.kt:2284`）。
2. 否则，`providerInstanceId` 在当前配置里存在 → 用那个实例的类型。
3. 否则，模型 ID（COALESCE 之后）在当前配置的模型列表 `liveModels` 里 → 用第一个匹配项的类型。
4. 否则 → `"unknown"`。

- 取值是两端相同的 rawValue：`anthropic`、`openAI`、`gemini`、`openRouter`、`openAIResponses`、`xAI`、`kimiCode`、`githubCopilot` 等（iOS `Providers/ProviderTypes.swift:6-34`，Android `data/model/ProviderConfig.kt:15-38`）【证实】。
- 向量 R22 覆盖这四步。

### 8.2 实例子行（provider 视图）

每一行的子 key：
- `providerInstanceId` 在当前配置里 → 这个 id，标签是实例名；
- id 不为空但已经不在配置里 → `"removed"`，所有已删除实例合成一行；
- id 为空 → `"unrecorded"`。

一个类型组的子 key **≥ 2 个**时才展开子行。子行排序：存在的实例按总量降序，然后是 `removed`，最后是 `unrecorded`（R08、R09）。

### 8.3 模型视图

- 组 key = `modelKey`，精确模式下是 `trim(id)`。
- 组内按服务商类型拆子行，同样只在 ≥ 2 个时展开（R06）。
- 归属状态桶（MEASURED、ESTIMATED 等）沿用设计文档 §3.4，**本期向量不锁**，见报告。

### 8.4 排序

- 每一层都按总 token 降序；总量相同时按 key 的码点升序。
- `"unknown"` 和模型未知 `""` 固定最后（R22）。
- Top 8 加「其他」合并属于 UI 规则，本期向量不锁。

---

## 9. 向量和校验

- **格式**：每组是 `{name, kind, description, records, options, expected, comment}`。`kind` 有四种：`parse_provider`、`parse_stored`、`model_key`、`report`。约定写在 JSON 顶部的 `conventions` 里。
- **两端接入方式**：
  - `parse_provider`：按 `options.protocol` 把 `records` 依次喂给解析和合并（§2、§3），比较五字段和 `cacheReported`。
  - `parse_stored`：逐条比较 `parseStoredUsage` 的结果。
  - `model_key`：逐条比较 `modelKey` 和精确 key。
  - `report`：用 `records` 构造 `UsageRow`，再用 `options` 构造查询，比较 `expected` 的**每一个字段**，包括 series 的边界、组顺序、标签、rawIds 和 children。
    - 浮点数：`hitRate` 比较 `round(x, 6)`，或者直接比较 `hitNum` 和 `hitDen`。
- **`check_vectors.py` 校验了**：
  - `report`：总量四项和 total / nonCached 的公式、hitNum 和 hitDen（含 cohort 推断）、每个 hitRate 等于 num/den、组总和与子行总和、activeDays、sessions、skipped、每个 series 桶的成员和总和、桶起点的 UTC 偏移确实是该时区当时的偏移、dailyAvg；
  - `parse_stored` 全字段；
  - `model_key` 全部；
  - `parse_provider` 只查非负和 reasoning ≤ output。
- **没有校验的**（只有手算的 comment 自证）：
  - `parse_provider` 的具体数值；
  - 组的顺序、标签和 rawIds；
  - `range.start`、`granularity`、`calendarDays` 本身；
  - `cacheBasis`、`reasoning`、`reasoningComplete`。
- 运行：`python3 -I check_vectors.py usage_test_vectors.json`，最后一行是 `0 failed of 44`。
  - 我另外在临时副本上植入了 7 种错误：小数、桶总数、DST 偏移、模型 key、活跃天数、命中率分母、推理截断。7 种都报了 FAIL。

### 覆盖对照（任务书要求 → 向量）

| 要求 | 向量 |
|---|---|
| 各 provider 正常 | P01 Anthropic、P04 OpenAI Chat、P05 Responses、P06 Gemini、P07 DeepSeek、P08 Kimi、P09 OpenRouter；报告层 R01 |
| 缓存读写 | P01、P09、P14、R01、R08 |
| reasoning 不重复计 | P04、R23、R01 |
| Anthropic 流式只在最后报 output | P02（另有 P03、P13） |
| 缺字段的旧数据 | S01、R04 |
| cacheReported 为 false / 无 → 命中率「—」 | R02、R03 |
| 复制会话跳过 | R05、R17 |
| 模型名合并和精确模式 | M01、R06、R07 |
| 同类型多实例 | R08 |
| 已删除实例 | R09 |
| 时区和 DST | R12、R13、R14、R25、R26 |
| 跨午夜 | R10、R11 |
| 空数据 | R15、R17、R26 |
| 单日数据 | R16 |
| 超大数字 | R20、S01（2^53−1） |
| 负数和乱数据 | S02、R21 |
| 额外 | P11、P12、P15（守卫和合并）、R18、R19（周 / 月粒度）、R22（类型回退）、R24（30 天跨月） |
