# shared 还是 workspace / where to put files
keywords: shared, workspace, 放哪里, 保存位置, where to save, 跨会话, cross-chat, 临时文件, temp files, 文件不见了
kind: faq
platform: ios,macos,android,windows
source: src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift, src/ios/Views/Chat/AIChatView/Overlays/EmptyChatDirectoryTimeline.swift
see_also: concepts/directories.md

- `/var/minis/workspace/` — only this chat. A new chat starts empty. Deleted when the chat is deleted. Use it for scripts, scratch data, intermediate files.
- `/var/minis/shared/` — every chat, kept until the user deletes it. Use it for results the user or another chat needs later. Organize by project (`shared/<project>/`). No temp files.
- `/tmp` — rootfs temp space, not shown in the app's file links; lost on rootfs reset.
- A file "missing" in a new chat usually sits in the old chat's workspace. Open that chat or ask the user to copy it to shared.
- Links: `minis://workspace/<f>`, `minis://shared/<f>` (concepts/minis-url-scheme.md).

## 常见问法
- 文件应该存哪 / where should I save this file
- 上个会话的文件找不到了 / I can't find a file from another chat
- 怎么让别的会话也能用这个文件 / make a file available to other chats
