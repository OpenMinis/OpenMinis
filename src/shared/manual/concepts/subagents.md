# 子代理 / Sub agents
keywords: 子代理, 子代理任务, 子任务, 委派, 派工, sub agent, subagent, subagent_task, helper, 花名册, roster, 自定义子代理, 通用子代理, General Sub Agent, 自动, Auto, model_choice, 默认主模型, 默认副模型, 思考强度, 推理强度, Override Reasoning, 并行, 并发, 排队, queued, 超时, timeout, 延长, extend, 恢复, resume, 中断, interrupted, callback, agent_callback, 回调, 烧 key, 记忆, minis-scheduled, child-of-current
kind: concept
platform: ios,macos
source: src/ios/Agent/Jobs/HelperRunner.swift, src/ios/Agent/Jobs/ModelTierResolver.swift, src/ios/Agent/Jobs/AgentCallback.swift, src/ios/Agent/Jobs/SubAgentTermination.swift, src/ios/Providers/SubAgentDefinition.swift, src/ios/Agent/Chat/ChatLifecycleSupport.swift, src/ios/Agent/Chat/AIChatViewModel+ToolDefinitions.swift, src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift, src/ios/Agent/Chat/AgentToolSwitch.swift, src/ios/Views/Settings/HelperSettingsView.swift, src/ios/Shared/Config/Collections/SubAgentsCollection.swift
see_also: config/topics/subagents.md, config/topics/chat.md, cli/minis-scheduled.md, faq/memory-soul.md

A sub agent is a second agent loop the main conversation starts with the `subagent_task` tool. It runs in a hidden child session, at the same time as the main chat, and reports its final answer back.

## 开关与入口 / Switch and settings
- Settings → Agent Runtime → Sub Agents (设置 → Agent 运行时 → 子代理任务). The switch at the top is on by default. Off: `subagent_task` and the roster are not sent to the model at all. Same switch: minis-config `chat.tools.subAgents`.
- If the user says "it never delegates", check this switch first.

## 花名册 / Roster
- One built-in agent, "General Sub Agent" (通用子代理任务): its name and description are fixed and it cannot be removed; its model, instructions and reasoning can be changed. Its instructions apply to every delegation that names no agent.
- Custom agents: up to 10 in total including the built-in. Name ≤ 40 characters (must be unique), description ≤ 200, instructions ≤ 4000.
- The main model picks an agent by its description, so write the description as "when to use this". Names and descriptions go into the main conversation's system prompt every turn; instructions go only to the child.
- Field paths for minis-config (`subagents.<id>.name / description / instructions / model_group / thinking`, `subagents.order`): config/topics/subagents.md, or `minis-config topic-help subagents`.

## 模型 "自动" / Model "Auto"
- A specific Model Group: every run of that agent uses it (if the group is gone, it falls back to the conversation's model and the result says `model_group_unavailable`).
- Auto (自动): the main model chooses per task with `model_choice`:
  - `same_as_me` (default): the same model / group as the current conversation.
  - `default_model`: the group set as Default Primary (默认主模型) under Model Groups.
  - `sub_model`: the group set as Default Sub (默认副模型).
  - If that group is not set or cannot route, it uses the conversation's model.
- So "sub agents all use my main model" is the normal result of Auto + `same_as_me`. To force a model, pin a Model Group on the agent.

## 思考强度 / Reasoning level
Sub agents do get a reasoning level. Order:
1. The agent's own "Override Reasoning" (覆盖思考强度) setting, if on.
2. Pinned Model Group → that group's default reasoning level.
3. Auto → the delegating conversation's current level, else the group default.
The result is capped at the model's own maximum; off stays off.

## 并行、排队与时间 / Parallel limit, queue, time
- At most 3 sub agents run at once per conversation. More are queued (up to 10 per conversation) and start when a slot frees; past that a delegation is refused. More than 3 delegations in one turn are queued too. Each conversation has its own 3.
- Time budget: default 10 minutes, at most 60 (`max_minutes`). About a minute before the end the main model gets an "expiring" callback and may extend (1-30 minutes each time, at most 5 times, still 60 minutes total).
- When time is up the sub agent gets one turn without tools to write its answer (up to 90 s), then it is stopped and returns status `timeout` with its progress so far. A timed-out run can be continued with `action=resume`.
- Tool rounds: same cap as the main chat (500).
- A sub agent cannot start sub agents of its own (depth 1).
- Several agents at once use quota (tokens) at the same time; a large fan-out costs more.

## 子代理能看到什么 / What a sub agent has
- Only the task text (+ optional context) the main model wrote. It does not see the main conversation.
- No memory: memory is off in every child session (GLOBAL.md and daily logs are not injected, no memory_get / memory_write). No SOUL.md persona either: its system prompt describes the task, not an identity.
- It uses the parent conversation's skills, MCP servers and workspace files, so files it writes are visible to the main chat.
- Browser: shared with the parent, at most 2 tabs of its own.
- It cannot ask the user (no user_ask) and cannot ask the parent; it makes assumptions and states them.

## Callback 是什么 / What a callback is
- With the default `wait=false` the tool returns at once (`running` + job_id). Later the app posts a message into the main chat: `<agent_callback kind="finished" …>` with the result (also on cancel, timeout or failure). It is written by the app, not by the user, and it starts a new turn of the main model.
- Other kinds: `progress` (only if asked with `progress_report`), `expiring` (time nearly up), `interrupted` (the app was closed while it ran).
- `interrupted` runs are not restarted automatically. Any run that is not running any more (interrupted, timed out, finished, cancelled) can be sent on with `action=resume` (+ `message`): the same child session goes on with all its context, inside the 60-minute total. The user can simply ask the main chat to resume it.
- `wait=true` blocks until the result; if the user sends a message meanwhile, it moves to the background and returns as a callback.
- Other actions of the same tool: `status`, `steer` (correct a running one), `cancel`, `extend`, `resume`.

## subagent_task 还是 minis-scheduled / Which to use
- Work to do now, with tools and many rounds → `subagent_task`.
- Something that must fire later or repeatedly (in 30 minutes, every day at 09:00, after another job) → `minis-scheduled` (cli/minis-scheduled.md). Its `--target child-of-current` also runs a hidden helper and posts the answer back, but on a schedule.
- One tool-less question to another model → `minis-model-use`.

## 常见问法
- 这子代理怎么开启呢
- 子代理里面选"自动"，默认分组和轻量分组指的什么
- 子代理好像不会携带分组指定的思考强度
- 这些 subagent 可以配置独立模型吗，委派子任务调用的全是主模型
- 子代理能读 global 记忆吗
- 子代理超时会怎样
- 子代理手动中断没法恢复吗 / 被中断没有继续按钮
- 三个子代理一起跑，会不会很烧 key
- 想要子代理列表
