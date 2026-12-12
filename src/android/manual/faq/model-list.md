# 模型列表：刷新、手动添加、新模型 / model list: refresh, manual add, new models
keywords: 模型列表, model list, 刷新, refresh, 拉不到模型, 拉取模型, 获取模型失败, 手动添加模型, Add Custom Model, model id, 模型 ID, 失效模型, 旧模型, 不删除, 自动删除, 7 天, 隐藏模型, Hidden, 删除模型, 新模型看不到, 新模型, 更新 App, 更新 TF, TestFlight, models.dev, 内置模型, built-in, 上下文窗口, minis-config add models
kind: faq
platform: android
source: src/android/app/src/main/java/com/openminis/app/data/repository/ModelListReconcile.kt
see_also: config/providers.md

## What Refresh does
- The list follows the provider's /models answer: new ids are added, ids it no longer lists are removed at once (with their edits and group membership). There is no waiting period.
- Nothing is removed when the answer is partial (more pages, cached), when it fails, or when it is empty: the current list is kept.
- Models the user added by hand are never removed by a refresh.
- From the agent: `minis-config set providers.<id>.refreshModels true` runs the Settings page's "Refresh model list" after the user confirms it, and waits for it. The reply's applied row has a `result` object: `ok`, `source` (vendor / built-in / models.dev / kept), `total`, `added`, `removed`, `listIncomplete`, and `warning` for a disabled provider. When the provider's own list was not used (no API key, no list to ask, the request failed) the reply is `ok: false` with `error` (`refresh_failed`, `auth_failed`, `timeout`) and a `reason` that says what stayed in the list; it is never reported as a success. It is not revertable; `get` returns null.

## 常见问法
- 刷新模型列表，供应商不再列出的模型不会自动删除吗
- 失效模型是不是 7 天后才删
- 手动删除的模型刷新后又出现了
- 拉不到模型 / 获取模型失败怎么手动加
- 新出的模型看不到，要不要更新 TF
- 上游隐藏的模型刷新后还在
