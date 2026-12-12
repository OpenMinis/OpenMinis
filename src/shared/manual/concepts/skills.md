# Skill 体系与官方仓库 / skills and the official repository
keywords: skill, skills, 技能, 技能库, SKILL.md, MinisSkills, 官方仓库, official repo, OpenMinis/MinisSkills, github, 安装 skill, 导入, import, 添加到 minis, 更新, 卸载, 删除, available_skills, more skills not shown, 触发, trigger, 不触发, 斜杠, slash, /技能名, skill-creator, 创建 skill, 打包, 分享, zip, 贡献, contribute, pull request, 第三方 skill, 风险, Minis Skills, minis://settings/skills, 备份, 同步, 被清空
kind: concept
platform: ios,macos,android,windows
source: src/ios/Agent/Session/SkillStore.swift, src/ios/Views/Skills/SkillsManagementView.swift, src/ios/Agent/Chat/AIChatViewModel+SlashCommands.swift, src/ios/Agent/Backup/BackupExporter.swift, src/ios/Shared/DeepLinkRouter.swift, src/android/app/src/main/java/com/openminis/app/data/repository/SkillRepository.kt, src/android/app/src/main/java/com/openminis/app/ui/settings/MinisSkillsBrowserScreen.kt, src/android/app/src/main/java/com/openminis/app/ui/chat/ChatViewModelSlashExt.kt, src/android/app/src/main/java/com/openminis/app/backup/BackupExporter.kt, src/windows/crates/minis-agent/src/session/skills.rs, src/windows/crates/minis-agent/src/session/skill_github.rs, src/windows/crates/minis-agent/src/session/slash.rs, src/windows/crates/minis-ui/src/skills/mod.rs
see_also: concepts/directories.md, deeplinks/routes.md

A skill is a folder of instructions (and optional scripts) the model reads when a task matches. Installed skills are global: every chat sees them, and deleting a chat does not delete them.

## 官方来源 / where to get skills
- Official repository: https://github.com/OpenMinis/MinisSkills - one folder per skill. Look here first.
<!--@platform ios,macos-->
- In the app: Settings → Skills (`minis://settings/skills`) → "+" → "Minis Skills / Minis 技能": a browser on that repository. Open a skill's folder and tap "Import This / 导入此项"; an installed skill of the same name asks to update.
<!--@end-->
<!--@platform android-->
- In the app: Settings → Skills (`minis://settings/skills`) → Minis Skills: a browser on that repository; import the skill you open.
<!--@end-->
<!--@platform windows-->
- In the app: Settings → Skills → "Minis Skills": a list of that repository's skills with an Import button on each.
<!--@end-->
- Finding an official skill (for the model):
  - List the folders: `curl -s https://api.github.com/repos/OpenMinis/MinisSkills/contents` (unauthenticated GitHub API, rate-limited per IP), or `gh api repos/OpenMinis/MinisSkills/contents` when `gh` is installed and logged in, or open the repository page with `minis-browser-use`.
  - Read a candidate's `description`: `curl -s https://raw.githubusercontent.com/OpenMinis/MinisSkills/main/<folder>/SKILL.md | head -20`.
  - Found one: tell the user its name and what it does, and ask them to import it in the app (the in-app entry above). The user installs it because its scripts will run in their shell. There is no command or tool for the model to install a skill; do not `git clone` or copy it into /var/minis/skills and treat it as installed.
- Skills from anywhere else: their scripts run in this device's shell, with access to /var/minis and the environment variables. Tell the user, and read SKILL.md and the scripts before installing or running one.

## Skill 是什么 / what a skill is
- `/var/minis/skills/<id>/SKILL.md`, plus optional `scripts/`, `references/`, `assets/`. `<id>` comes from the name.
- SKILL.md starts with frontmatter: `name`, `description`<!--@platform ios,macos,windows-->, optional `version`<!--@end-->, then Markdown instructions. Windows (CRLF) and old Mac (CR) line endings and a leading BOM are accepted.
<!--@platform ios,macos,windows-->
- A missing opening `---` is tolerated when the leading lines look like `name: …`; with no frontmatter at all the skill imports as "Untitled Skill".
<!--@end-->
<!--@platform android-->
- Without `---` … `---` frontmatter and a `name:` the import is refused ("missing YAML frontmatter or 'name:' field").
<!--@end-->
- On / off: globally on the Skills page, and per chat ("Skills in Session"). A skill that is off for this chat is not listed to the model.
- Built in: `skill-creator` (installed by the app, upgraded with it).
<!--@platform ios,macos-->
- In the in-app backup (category Skills) and synced by iCloud.
<!--@end-->
<!--@platform android-->
- In the in-app backup. Sync of skills: not found on this platform.
<!--@end-->
<!--@platform windows-->
- In the in-app backup, and synced.
<!--@end-->

## 安装、更新、卸载 / install, update, remove
- Official browser (above).
- GitHub link: Settings → Skills → Import → GitHub URL of a SKILL.md (`github.com/user/repo/blob/main/<skill>/SKILL.md`); the other files of that folder are downloaded too.
- Paste SKILL.md text, or pick a file: `SKILL.md`, `.skill` or `.zip`.
- By hand: create `/var/minis/skills/<name>/SKILL.md`; the app picks up new folders when it reloads skills (launch, return to the app, or Rescan on the skill page).
- Importing a skill whose name is already installed replaces it.
- Update: from its source URL (skills imported from a link), from a file, or rescan after editing the files. Remove: Delete on the skill's page<!--@platform windows--> or the trash button on its row<!--@end-->.

## 模型怎么发现与触发 / how the model finds and uses skills
- The system prompt has a "Skills:" section with `<available_skills>`: name, description (cut at 200 characters) and path of each skill. The instructions themselves are not in the prompt: read the SKILL.md in full before using a skill.
- At most 20 are listed. With 20 or fewer enabled, all of them, newest first. With more: built-in skills, then up to 10 changed in the last 7 days, then the most used (a use = reading its SKILL.md). Then one line: `N more skills not shown above: <names>. List or search /var/minis/skills/ to find the rest.`
- The Skills section also says: when no installed skill fits the task, look for an official skill in the GitHub repository https://github.com/OpenMinis/MinisSkills (how: "Finding an official skill" above).
- So a skill missing from the list may still be installed: `ls /var/minis/skills`, `rg -il '<keyword>' /var/minis/skills/*/SKILL.md`.
<!--@platform ios,macos,android-->
- Typing `/` in the composer lists the enabled skills; picking one only inserts `/<name> ` into the message. The app runs nothing: the model sees the text and decides to read that SKILL.md.
<!--@end-->
<!--@platform windows-->
- The `/` menu lists skills as `skill:<id>` rows; what picking one does is not verified on this platform.
<!--@end-->
- The model decides when to use a skill, from the description and the user's words. Naming the skill ("用 xxx skill") is the surest trigger.

## 创建与分享 / create and share
- Ask for a new skill: the built-in `skill-creator` guides it. Minimal SKILL.md:
  `---` / `name: my-skill` / `description: what it does and when to use it` / `---` / instructions.
- The description decides triggering: say what it does and when, with words a user would type.
<!--@platform ios,macos-->
- Share: zip the folder - `cd /var/minis/skills && zip -r /var/minis/shared/my-skill.zip my-skill` (`apk add zip` if missing) - and the other person imports the .zip.
<!--@end-->
<!--@platform android,windows-->
- Share: the skill's page → export as .zip; the other person imports the .zip.
<!--@end-->
- Contribute to the official repository: a pull request to OpenMinis/MinisSkills. Its README's checklist: lower-case kebab-case folder name, SKILL.md with `name` and `description`, body under 500 lines (more in `references/`), no secrets, scripts in `scripts/`.

## 排障 / troubleshooting
- Does not trigger: not in the listed 20 (search as above), switched off for this chat, or a vague description. Name the skill in the request.
- Installed but not visible / named "Untitled Skill": the frontmatter is broken; fix SKILL.md and rescan.
- Another skill vanished after an import: same name, so it was replaced.
<!--@platform ios,macos-->
- Skills empty after a reboot or crash: before the device's first unlock the skill list was read as empty; since 2026-10-19 the app waits instead. Whether older reports were this: not verified.
<!--@end-->

## 常见问法
- 官方 skill 在哪 / where are the official skills
- 这个怎么添加到 minis / how do I install this skill
- 怎么打包技能库 / 怎么分享 skill / how do I share a skill
- skill 不触发 / 为什么没用我装的 skill / my skill is not used
- 装了 skill 看不到 / installed skill does not show up
- 怎么写一个 skill / how do I create a skill
- 怎么给官方仓库贡献 skill / contribute a skill to MinisSkills
