# minis:// 资源链接与 offload / resource URLs and offloads
keywords: minis://, 资源链接, resource url, 预览, preview, minis_url, percent-encode, 百分号编码, 中文文件名, <!--@platform ios,macos,windows-->auto_play, <!--@end-->offloads, 截断, OUTPUT TRUNCATED, 输出太长, file_read, 占位符, CONTEXT OFFLOADED
kind: concept
platform: ios,macos,android,windows
source: src/ios/Agent/Chat/AIChatViewModel+SystemPrompt.swift, src/ios/Agent/Chat/AIChatViewModel.swift, src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift, src/ios/Agent/Chat/AIChatViewModel+Offloading.swift, src/android/app/src/main/java/com/openminis/app/sandbox/TerminalSanitizer.kt, src/android/app/src/main/java/com/openminis/app/data/ContextOffload.kt, src/windows/crates/minis-agent/src/chat/tools.rs, src/windows/crates/minis-agent/src/chat/file_tools.rs
see_also: deeplinks/writing-rules.md, deeplinks/routes.md, concepts/directories.md

## Resource URLs
`minis://<dir>/<path>` = `/var/minis/<dir>/<path>` of this chat (attachments, workspace, shared, offloads, browser, ...). Whether a mounts/ path works as a resource URL: not verified.
- In chat: Markdown image `![d](minis://attachments/a.png)` for png/jpg/gif/webp, mp3/m4a/wav, mp4/mov/m4v; Markdown link `[f](minis://workspace/f.md)` for everything else (tap = native preview: text/code, HTML, PDF, media).
- Percent-encode the path (spaces, Chinese, emoji). The `minis_url` a file tool returns is already encoded — reuse it.
<!--@platform ios,macos,windows-->
- File tools (file_read / file_write / file_edit) take the guest path, not the URL: `minis://shared/a.md` gets `Error: Invalid path: minis://shared/a.md`; pass `/var/minis/shared/a.md`.
<!--@end-->
<!--@platform android-->
- File tools (file_read / file_write / file_edit) take the guest path, not the URL (`Error: Cannot resolve path: ...`); pass `/var/minis/shared/a.md`. Only read_image also accepts a `minis://` URL.
<!--@end-->
<!--@platform ios,macos,windows-->
- Audio auto-play: append `?auto_play=true` (only when the user asks to hear it now).
<!--@end-->
- The built-in browser / browser_use can open resource URLs; relative paths inside an HTML page resolve against it.
- Action links (`minis://settings/...`, `open_terminal`, `action/...`, `views/...`) are app deep links, not resources: Markdown links in chat only, never browser_use. See deeplinks/.
- In the shell: `minis-open /var/minis/workspace/x.md` previews a file in-app (cli/minis-open.md).

## Offloads (long tool output)
<!--@platform ios,macos,windows-->
- A tool result longer than 15000 characters is saved whole to `/var/minis/offloads/<tool>_<unix-time>_<first 8 of tool id>.txt`. The chat keeps a cut version (shell_execute / browser_use: head + tail) ending in `[OUTPUT TRUNCATED] Full output (N chars) saved to: <path>` and "Use file_read tool to read the complete output."
<!--@end-->
<!--@platform android-->
- Shell output longer than 50000 characters is cut to head + tail with `[... N characters omitted ...]` in the middle; the full text is not saved. Redirect long output to a file (`cmd > /var/minis/workspace/out.txt`) and read parts of it.
<!--@end-->
- Under context pressure, older tool results are moved to `/var/minis/offloads/tools/` and replaced by a `[CONTEXT OFFLOADED]` placeholder. `file_read` the path inside it to get the content back.
- Never write a placeholder back into a file: file_write / file_edit refuse it (errors/tool-errors.md).

## 常见问法
- 图片怎么在聊天里显示 / how to show an image in chat
- 中文文件名链接打不开 / link with Chinese file name doesn't work
- 输出被截断了怎么看全部 / output was truncated, how to read all of it
- minis:// 链接能在浏览器里打开吗 / can browser_use open minis://
