# Changelog

All notable changes are listed here. The format follows [Keep a Changelog](https://keepachangelog.com/),
and versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.2.1] - 2026-12-27

### Added

- A Usage widget for the Home Screen, small and medium: an agent's limits, how full they are and when
  they reset, with a button that has the computer read them again. It needs an app group from whoever
  signs the app.
- A space in the empty field takes the suggested prompt, as a swipe does, and the suggestion says so.

### Changed

- Writing is always in the card, with the model beside the +. The one-line form used while the phone
  stood half open is gone.
- Beside a list on an unfolded iPhone Duo, the composer rests level with the list's bar.

### Fixed

- The relay session was let go about half a minute after leaving the app, so coming back meant
  connecting again. It is kept, as before 0.2.0.
- A chat whose model choices couldn't be read as it opened offered only the agent in its menu until a
  turn ended. They are read again.
- A long chat could scroll up by itself a moment after it opened.
- A message of only a file showed twice after it was sent.
- A queued message showed no buttons and no sign of waiting until the computer had listed it. It shows
  as on its way.
- The model chip could overlap the words in the composer on iPhone Duo.

## [0.2.0] - 2026-12-25

The app now does what Orca's own mobile client does, and it has layouts for iPhone Duo.

### Added

- iPhone Duo, unfolded: a page opens beside its list. Drag the line between them to any width, or put
  the list away to read on the whole screen. Both sides lay out again as the line moves.
- iPhone Duo: drag a tab out of the strip to open two sessions side by side.
- iPhone Duo, half open like a laptop: the lower half is kept for typing, the composer sits on the
  keyboard and the bars hide while you type.
- A screen orientation lock of the app's own, in the session menu.
- Chat: switch to another agent with the next message, move a conversation between a terminal and a
  chat, and hand a past session to another agent or resume it.
- Chat: pick permissions, plan and goal modes, skills and Orca's commands from the composer. Requests,
  the queue and errors dock above it; queued messages fold into a pill and drag into order.
- Chat: a menu on each message, rewinding files, and a sent message that stays at the top while its
  reply comes in. A very long message shows only its start.
- Chat: answers draw pages, pictures, diagrams, callouts, folded sections and tables with pictures in
  their cells. Steps read as sentences and open in sheets, and a turn lists what it changed.
- Chat: usage limits, sign-in, retries, turn outcomes and CI results in the transcript, and cards for
  bots, automations and connectors that can be answered in place.
- Chat: Translate for selected text, on a full-screen page. Quote is back.
- Chat: uploads show how far they have come, tall screenshots are cut into readable pieces, and photos
  are picked in one tap.
- Chat: write to agents in terminals, change a terminal agent's model and effort, answer workers and
  paired servers from the coordinator, and mention bots from the @ list.
- Dictation on the phone or through the computer, with a meter, retry and hold to talk. It carries on
  in a pill when its chat or terminal is left.
- Bots: lists with their chats and what needs you, group chats with members' turns live, items to
  answer, move, snooze and comment on, and a bot's soul, memory, skills and tools.
- Bots: connect Slack, Linear, GitHub, Google, Composio and webhooks, start from templates, share a bot
  by link, and chat with agents teammates shared.
- Automations: search the list, filter runs and edit one in a sheet.
- Computers: update Orca and agent CLIs from the phone, with the release notes first or overnight.
  Relay preferences per computer, a Hosts settings page, and the servers behind a computer with their
  workspaces, chats, bots, agents and tasks.
- Workspaces: add a project from the phone, choose the repositories of a multi-repo workspace, act on
  a workspace from its row, and order the list by each family's latest activity or flat.
- MCP servers: add, share, sign in to and move a computer's servers.
- Source control: resolve conflicts file by file, read branch and commit diffs, force push after a
  rebase, search branches, and hand a failed commit to an agent.
- Review: leave notes on diff lines and send them to an agent, mark files viewed, see pull request
  threads in the diff, with lines coloured by syntax.
- Pull requests: create one from the phone, GitLab merge requests, check errors and logs in place,
  comment threads on their own page, and merging a stacked pull request with those below it.
- Tasks: three tabs for what's yours and every source, comment, close, merge and start a workspace
  from an item's page, with every project field shown.
- Terminal: a key toolbar with shortcuts and history, quick commands, typing prediction, two terminals
  side by side or stacked, links that open on a tap, and JetBrains Mono, Fira Code and Geist Mono.
- Files: edit, create, upload and search a workspace's files. Unsaved notes are kept, and leaving asks
  about them.
- Home: an activity inbox, published artifacts, Feed led by what needs you, bots as a strip of faces,
  and three tabs of your choosing in the bar with the rest under More.
- Agents: group, filter and page the list, and mark rows read or clear them.
- Pairing: confirm a link before pairing, scan or paste one, and finish a pairing the app was closed
  in the middle of.
- Notifications: live alerts, dismissals that follow the desktop, and taps that open the right page.
- Accounts: sign in from the phone, live usage for every login, and switching profiles from a chat.
- Settings: regrouped pages, a daily check for a new release, eight more languages, and the build's
  commit in About. The app reopens where it was left and follows the phone's text size.
- Diagnostics: crash and connection reports are kept on the phone to copy and share.
- Offline: the last items, tasks, automations, changes and stats show until the computer answers.
- The official app's `orca://` page links open here.

### Changed

- A new chat starts with the model picked last, not Claude Sonnet.
- A workspace that is done and read shows no dot.
- Texts use the official app's current words.
- The IPA ships without debug symbols and without the math fonts formulas never use.

### Fixed

- The Live Activity showed the message you sent, not the agent's latest words, and its light sat off
  centre.
- The chat jumped when older messages loaded above or a queued message went out, and flickered when
  pulled past its end.
- The app froze and was closed when the keyboard opened with messages queued.
- The context ring stood still through a turn and after compaction.
- A downloaded file was fetched again each time it was shared.
- Bold or italic text beside a line break lost its emphasis.
- A removed computer's keys stayed in the Keychain.
- A tab's label sat off centre after the strip changed width.

## [0.1.10] - 2026-12-09

### Added

- The Usage tab shows limits for the other agents the desktop reads them for, Antigravity among them: a
  bar per model pool, then the month and week, and the desktop's reason when it couldn't read them.

## [0.1.9] - 2026-12-08

### Added

- The + menu lists every agent the desktop finds for the workspace, its default first, instead of only
  Claude and Codex. Agents other than those two start through the desktop, which opens a chat where it can
  run one.

### Fixed

- DeepSeek Harness, Antigravity and other agents drawn from a logo showed no icon in the menu or on
  their tabs.
- Words an agent wrote between two commands could stay hidden until the chat was reopened.
- Starting an agent from the phone (the + menu, or fixing checks in source control) was refused by the
  desktop with "Malformed launch operation id".

## [0.1.8] - 2026-12-04

### Changed

- The terminal is presented as iGhostVT presents one. It fills the tab down to the keyboard, a tap raises
  or lowers the keyboard, and the grid follows what is left above it. The resting key row, the Live input
  field and its image and dictation buttons are gone.
- The app is named Orca iOS on the Home Screen.

### Added

- Settings › Terminal › Accessory Keys: choose, reorder and add the keys on the bar above the keyboard.
- Find in a terminal, from its long-press menu.
- Copy as One Line, Open Link and Find Selection for selected text in a terminal.
- Dropping a picture on a terminal uploads it to the desktop and types its path, as pasting one does.

### Fixed

- A terminal opened in a new tab showed scaled down to the desktop's width until something resized it.
- The Dynamic Island cut the status light's glow off in a straight line on its right.

## [0.1.7] - 2026-12-03

### Fixed

- A tab on a workspace that hadn't connected couldn't be closed. A tab now leaves the strip as soon as
  it is closed, and the desktop is told then or when it is next reachable.
- A close the desktop refused did nothing. The tab stays and the app says it couldn't be closed.

## [0.1.6] - 2026-12-03

### Fixed

- A message sent after a shorter one could leave a tall empty gap under its bubble, most of a screen
  for one with an image. New in 0.1.5.
- A message that hadn't gone out when the app left for the background stayed dimmed in the chat until
  the app was restarted. It is sent again when the chat reconnects; one that still doesn't go says
  "Message not sent", and tapping it offers Retry or Delete.

## [0.1.5] - 2026-12-03

### Changed

- The two-line Picture in Picture is now the mini status bar: its rows move and rotate more smoothly, a
  single agent's row grows into two as it has more to show, and the skip and pause controls step through
  agents by hand.

### Fixed

- The chat jumped up and down while a long reply streamed in, and sometimes on a fast scroll up. Rows are
  measured before they show, and what you are reading stays in place when something above it changes.
- Following a reply as it arrives glides to each new line instead of stepping.
- Titles kept the old appearance's colors after switching between light and dark.

## [0.1.4] - 2026-11-25

### Added

- Codex's speeds in the model menu: Fast mode when Fast is its only tier, a Speed menu when there are more.
- The two-line Picture in Picture shows one row per agent with its working subagents' marks, pins a
  group that needs you at the top, and names the desktop when the same title runs on more than one.

### Fixed

- An image Codex viewed or made showed as the words "Viewed image" without the picture.

## [0.1.3] - 2026-11-24

### Added

- Delete a workspace from its long-press menu; a folder workspace leaves Orca and stays on disk.
- Child worktrees show under their parent, folding and unfolding from a count on the parent row.
- The two-line Picture in Picture scrolls one row at a time when three or more agents work, and shows
  each agent's total tokens.

### Fixed

- Scrolling up a chat jumped and showed blank screens.
- A project's workspace count didn't drop after one was deleted.

## [0.1.2] - 2026-11-24

### Fixed

- A crash, and blank gaps in a chat, when a reply grew while its row was still being prepared.
- The chat flickering while rows kept re-measuring each other.
- Stopped subagents and workers stayed in the toolbar above the composer.

## [0.1.1] - 2026-11-24

### Added

- Subagents and Orca workers in chat, grouped under their parent in workspace and agent lists.
- An optional two-line Picture in Picture that cycles through working agents on every paired desktop.
- Terminal agent sessions open as a read-only chat.

### Fixed

- A reply that arrived whole could stop halfway on screen until the chat was reopened.
- A notification about the workspace on screen still showed, and tapping it opened the workspace again.
- A desktop could stay on loading after its connection dropped mid-refresh.
- Picture in Picture opens on leaving only for the chat's own turn, not for a subagent left running.

## [0.1.0] - 2026-11-24

### Added

- Native Swift and UIKit client for Orca on iOS 26: pairing, Feed, Bots, Agents, Usage, Automations,
  workspaces and tabs, a Ghostty terminal, source control and pull requests, Tasks, browser tabs and settings.
- Live Activities and the Dynamic Island, Picture in Picture for chats and terminals.
- Push notifications through a community gateway on Cloudflare Workers.
- Chat: quote, `/btw` side questions, send-or-queue, streaming thoughts and replies, tool calls that expand in
  place, a context usage ring, tappable file paths.
- Composer: paste and drop attachments, photos and videos picked in place, `/` commands and `@` file mentions.
- Settings › Orca iOS: sending, tips, hidden tabs, Picture in Picture and Live Activities.
