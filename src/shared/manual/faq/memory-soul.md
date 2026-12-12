# 记忆与灵魂 / Memory and Soul
keywords: 记忆, memory, 全局记忆, GLOBAL.md, 每日记忆, 日志记忆, daily log, YYYY-MM-DD.md, memory_write, memory_get, 灵魂, Soul, SOUL.md, 人格, 人设, persona, 性格, 头像, 上限, 长度限制, 2000, 1600, 字数, token, 注入, inject, 关闭记忆, memory.enabled, /memory, 会话中的记忆, Memories in Session, 记忆隔离, 串记忆, 共享, 子代理记忆
kind: faq
platform: ios,macos
source: src/ios/Agent/Chat/AIChatViewModel+MemoryTools.swift, src/ios/Agent/Chat/AIChatViewModel+AgentLoop.swift, src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift, src/ios/Agent/Chat/AIChatViewModel+ToolDefinitions.swift, src/ios/Agent/Chat/AIChatViewModel+RequestBudget.swift, src/ios/Agent/Chat/AIChatViewModel+Persistence.swift, src/ios/Agent/Chat/ChatStore+SessionDeletion.swift, src/ios/Agent/Session/SoulStore.swift, src/ios/Agent/Jobs/HelperRunner.swift, src/ios/Views/Settings/MemoryManagementView.swift, src/ios/Views/Settings/SoulSettingsView.swift, src/ios/Views/Chat/SessionMemoryView.swift
see_also: config/topics/memory.md, config/topics/soul.md, concepts/directories.md, concepts/subagents.md

## 三个文件 / The three files
All in one folder, /var/minis/memory/ (Settings → Memory shows the files):
| file | what | who writes it |
|---|---|---|
| GLOBAL.md | long-term preferences and conventions | the user (Settings → Memory), or the model with file_edit / file_write only when the user asks to save something globally |
| YYYY-MM-DD.md | daily log, one file per day | the model with memory_write; each entry gets a timestamp and is added at the top of today's file |
| SOUL.md | persona: name, icon, style, language, personality body | Settings → Soul (灵魂), or minis-config `soul.*` (config/topics/soul.md); icon image is SOUL.icon.png beside it |

## 什么会进上下文 / What is injected
Read from disk again at the start of every agent run (each message the user sends), so edits apply from the next message.
- Memory on for the session:
  - GLOBAL.md: the whole file. There is no length cap on it, so a long GLOBAL.md costs tokens on every request.
  - Daily logs: the 3 most recent non-empty logs within the last 30 days, first 200 lines of each (the newest entries, because entries are added at the top). Older content: the model searches with memory_get.
  - Tools memory_get / memory_write are offered.
- SOUL.md: in every normal chat, whether memory is on or off: the name in the identity line, the `style` line, and the personality body. The icon / avatar image is never put into the prompt.
- Sub agents and minis-model-use get neither memory nor SOUL.md (concepts/subagents.md).
- In a very long chat (from about 100k context tokens) the app adds a short reminder that SOUL.md / GLOBAL.md still apply.

## Soul 正文长度上限 / Soul body limit
- 3000 units, counted by the app's own rule, the same on every platform (it is not the model's token count): each CJK character or CJK punctuation mark = 1, each word of other text (split by spaces) = 1, mixed text adds both. A pure Chinese body is about 3000 characters; an English body about 3000 words.
- Settings → Soul shows the count as "N / 3000 tokens"; over the limit Save is disabled. minis-config refuses it too.
- A SOUL.md over the limit that got onto disk another way (shell, another device) is not cut: the whole personality body is left out of the prompt (name and style stay) until it is shortened.
- The limit is only on the body. GLOBAL.md and daily logs have no such cap.

## 记忆开关 / Memory switch
- Settings → Memory → "Enable Memory for New Sessions" (新会话默认启用记忆), minis-config `memory.enabled`: the default for NEW chats only. Existing chats keep their own setting.
- Per chat: the `/memory` slash command toggles memory for this chat.
- Memory off for a chat = GLOBAL.md and daily logs are not injected AND memory_get / memory_write are removed. Reading and writing via those tools both stop; there is no "read only" or "write only" mode.
- SOUL.md is not affected by the memory switch.
- Off does not lock the folder: if the user asks, the model can still open /var/minis/memory/ files with file tools.
- "Memories in Session" (会话中的记忆) in the chat's menu (shown only while memory is on) lists what was injected and the memory reads / writes of this chat.

## 共享与隔离 / Shared, not isolated
- There is one memory folder for all chats: no per-chat or per-persona memory. A daily-log entry written in chat A is in chat B's prompt from B's next message.
- There is one SOUL.md (one persona) for all chats.
- To keep things apart, write rules into GLOBAL.md (for example "notes about project X only matter when I talk about project X"), or turn memory off for that chat.

## 常见问法
- soul 上限是多少？3000 token 是怎么算的（以前是 2000，安卓以前是 1600 字 / 1000 词）
- 记忆隔离？会话记忆能不能隔离
- 先开启的会话读到后开会话写的记忆
- 关闭记忆是不是读写都关了，能不能只读不写
- 会注入记忆上下文，好像没有单独开关，只能在全局里关掉吧
- 子代理能读 global 记忆吗
- soul.md 里的头像是 base64，会进上下文吗
- GLOBAL.md 和每日记忆有什么区别
