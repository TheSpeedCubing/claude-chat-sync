# claude-chat-sync

Keeps the **Code** chat list of the Claude desktop app the same across every account signed in on one Windows PC, including chats that run in **WSL** or over **SSH**.

> Unofficial. Not made or supported by Anthropic. It reads and writes files inside the Claude desktop app's data folder, whose format is not a public interface and can change with any app update. Back up that folder before first use.

## Why

The Claude desktop app keeps a separate Code chat list for each account and organization. After you switch accounts, chats you started under the other account are gone from the sidebar, even though their transcripts are still on disk.

## How it works

Each Code chat is stored in two parts:

| Part | Where | Per account? |
|---|---|---|
| List entry `local_<id>.json` (title, last activity, transcript id, WSL/SSH connection) | `%LOCALAPPDATA%\Claude-Data\claude_pzs8sxrjxfjjc\claude-code-sessions\<account>\<org>\` | Yes |
| Transcript `<id>.jsonl` | `.claude\projects\` on Windows, inside the WSL distro, or on the SSH host | No |

The script copies only the **list entries** between the `<account>\<org>` folders. The copied entry still points at the same transcript, so the other account can open and continue the chat. WSL and SSH chats work the same way, because their connection settings (`wslConfig`, `sshConfig`, remote transcript path) are inside the entry.

Every 5 seconds it:

1. **Adds** a chat missing from an account's list, using the copy with the latest `lastActivityAt`.
2. **Updates** an older copy, only in an account that is **not** signed in, and only when the newer copy continues the same conversation (its transcript id history contains the older one). Otherwise it logs a `conflict` and leaves both alone.
3. **Removes** a chat deleted in one account from the other accounts' lists (again only accounts not signed in). A copy that was used after the deletion is kept.
4. With `-TitlePrefix`, **adds a prefix** such as `[local] ` to the start of every chat title that lacks it: in the entries it copies, and in existing entries of accounts not signed in. Chats with no title yet are left alone.

Safety:

- Existing files in the signed-in account's folder are never changed or removed, because the app owns them while it runs. Missing entries are still added there.
- Files are written to a temporary file first, then moved or swapped in, so the app never reads a half-written file.
- An entry is backed up before it is replaced by one with a different transcript id, or removed.
- Only one copy runs at a time.

## Requirements

- Windows, Claude desktop app installed from the MSIX package (data in `%LOCALAPPDATA%\Claude-Data\claude_pzs8sxrjxfjjc`)
- Windows PowerShell 5.1

For another install location, pass `-Data <folder>`.

## Install

```powershell
powershell -ExecutionPolicy Bypass -File .\Watch-ClaudeChats.ps1 -Install
```

This copies the script to the `-State` folder (default `%USERPROFILE%\ClaudeChatSync`), registers a scheduled task `ClaudeChatSync` that starts at logon, and starts it now. To keep the log and backups next to a cloned repo instead, run it with `-State .` from the repo folder; they are git-ignored.

Preview what one pass would do, without writing anything:

```powershell
powershell -ExecutionPolicy Bypass -File .\Watch-ClaudeChats.ps1 -DryRun
```

## Usage

Nothing to do day to day: use the app and switch accounts as usual.

| Task | Command |
|---|---|
| Status | `Get-ScheduledTask -TaskName ClaudeChatSync` |
| Recent log | `Get-Content "$env:USERPROFILE\ClaudeChatSync\sync.log" -Tail 20 -Encoding UTF8` |
| Pause (starts again at next logon) | `Stop-ScheduledTask -TaskName ClaudeChatSync` |
| Resume | `Start-ScheduledTask -TaskName ClaudeChatSync` |
| Uninstall (keeps log and backups) | `powershell -ExecutionPolicy Bypass -File "$env:USERPROFILE\ClaudeChatSync\Watch-ClaudeChats.ps1" -Uninstall` |

### Parameters

| Parameter | Meaning |
|---|---|
| `-Install` / `-Uninstall` | Add or remove the logon task |
| `-Once` | One pass, then exit (pause the task first, or it reports `Already running.`) |
| `-DryRun` | Report only, write nothing |
| `-Accounts` | Comma-separated `account` or `account/org` id prefixes to sync; empty means all. Saved by `-Install` |
| `-TitlePrefix` | Text put in front of every chat title, e.g. `'[local] '`; empty (default) changes no titles. Saved by `-Install` |
| `-Seconds` | Interval between passes, default 5. Not saved by `-Install` |
| `-Data` | The app's data folder. Saved by `-Install` |
| `-State` | Where the installed script, log and backups go, default `%USERPROFILE%\ClaudeChatSync`. Saved by `-Install` |

To change `-Accounts` or `-TitlePrefix`, pause the task, then run `-Install` again with the new value.

### Log

`sync.log` lines are `add`, `update`, `title` (prefix added), `delete`, `kept` (used after deletion, so not removed), `conflict` (conversations diverged, left alone) and `error`.

## Backups

| Folder | Holds | File name |
|---|---|---|
| `replaced\` | An entry replaced by a copy with a different transcript id | `<time>-<account>-local_<id>.json` |
| `deleted\` | An entry removed because the chat was deleted elsewhere (one per conversation) | `local_<id>--<transcript id>.json` |

They are never cleaned up automatically; delete old files when you no longer need them.

To restore a removed chat: quit the app, pause the task, copy the backup into an account folder as `local_<id>.json`, and delete every `deleted_<id>` marker for that id under `claude-code-sessions`. If a marker is left, the next pass removes the entry again.

## Limits

- Only list entries are copied. A transcript must still exist where the entry points: the WSL distro must still exist, the SSH host must be reachable, and the transcript file must not have been removed.
- One PC only; nothing is synced between computers.
- Chats started with the `claude` CLI, in WSL or elsewhere, are not in the app's list and are not added to it.
- Two copies of a chat that diverged are not merged.
- Updates, removals and title prefixes reach the signed-in account only after you switch away from it.
- The app may write a chat's title back without the prefix when you use it. The prefix comes back in the other accounts on the next pass, and in that account after you switch away.
- After a new account's first sign-in, the app may show an empty list even though the entries were added a few seconds later. Restart the app or switch accounts to see them.

## License

[MIT](LICENSE)
