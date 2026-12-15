# Privacy and data handling in Agent Garrett

These choices are available starting in Agent Garrett 1.1.57. **The desktop app and hosted service cannot promise anonymity.** A local chat command and a temporary hosted question have different privacy properties.

| Choice | Who receives the text | What Garrett saves for chat | Features |
| --- | --- | --- | --- |
| `garrett private` | The model server you select on this computer | Conversation context in process memory until reset or exit. No Garrett profile or chat transcript created by this command. | Text only, without sign-in |
| `garrett temporary` | The running app and the Garrett hosted service under your account | No new harness chat, memory entry or transcript. Hosted usage, network metadata and service records can remain. | One text question |
| Desktop chat, tasks and swarms | The hosted model and, depending on the work, websites, connected accounts and other services | The profile can hold history, tool results, memory, files, images and logs. | Local tools, files and automation |
| Web chat opened in the app | Your hosted web chat and its services | The service keeps the chat. A local copy can also exist. | A reply continues the hosted conversation |

## Share a local model with your family

Starting in 1.1.58, the Family organizer can choose an installed Ollama model in **Settings → App → Host → Find local models**. Keep Desk and the model server running. The organizer can stop sharing with **Turn off**. A host configured with `GARRETT_FAMILY_MODEL` uses that setting until the host administrator changes it.

Sign in to the local web app on a trusted network. Choose **Private chat** and enter your own connection code from **Plan & settings**. Keep the code private. You can revoke it from your Garrett account. Use a protected connection when accessing the host from another device.

Garrett checks membership online. The check omits the text and the raw connection code. The host receives the conversation and sends it to the selected local model. The host operator and model server can read or log messages. Use a host and model you trust.

This chat keeps its history in the open dialog. **Close & clear** discards that history. Garrett creates no saved conversation and uses no hosted AI credits for these messages. If the model is unavailable, the request fails without switching to hosted AI. Regular chat and the private chat command below are separate features.

## Use local text chat

Run a model server you trust on this computer first. It must accept non-streaming requests at `http://127.0.0.1:PORT/v1/chat/completions` without a key. Garrett does not install, select or download a model for you. Replace the example port and model identifier with yours.

```sh
garrett private --port 8080 --model LOCAL_MODEL
```

Wait for the prompt, then type one line at a time. Use `/clear` to discard prior turns from subsequent requests. Use `/exit` to finish. The command accepts up to 8,192 UTF-8 bytes per line and keeps at most 16 exchanges or 64 KiB of conversation text. Start a fresh context at the limit.

- This process skips startup of the Garrett desktop, updater, account, server and profile. It sends messages and the model name to numeric loopback without Garrett credentials. It offers no tools, browser, saved memory, scheduling, uploads or hosted fallback.
- A local process can log or forward everything it receives. Check the server, model and port yourself. A local address alone says nothing about what the listening program does. Other already-running apps, including a separate Garrett instance, continue their own work.
- Terminal scrollback, clipboard history, screen recording, OS diagnostics, paging and the local model's records are outside this command. Resetting context cannot withdraw a request or erase those records. Avoid putting a prompt on a shell command line.
- Use the dedicated command. A misplaced `--private`, `--temporary` or `--offline` on ordinary chat or work commands is refused before submission. There is no offline swarm or private desktop toggle in this build.

## Ask one hosted question

Start the local desktop app and sign in. Run the command separately.

```sh
garrett temporary
```

The CLI discloses the account link before accepting input. Type a single line up to 1,536 UTF-8 bytes. The CLI needs local authentication and makes one request to the local app. The app checks the user and local connection and constructs a fresh, non-streaming hosted request with one user message. It bypasses ordinary chat files, history, saved memory, tools, data recording and chat sync. It refuses a body that would require a temporary transport file, including some heavily escaped inputs.

The hosted service still receives the request and can associate it with an account. This build provides no evidence of provider-side erasure, zero retention or exclusion from training. The command never changes your ordinary chat defaults.

## Desktop controls and upgrades

- To save **web history**, open your signed-in account settings and enable **Import recent web chats on this computer**. The choice starts off and expires on sign-out, account change or server restart. Turning it off stops background imports. Prior copies remain. Creating or replying to a web chat still contacts Garrett and can save a local copy.
- **Cloud backups** require separate permission even after connecting Cloudflare. Confirm the destination account for a manual upload or automatic backup. Automatic consent expires on disconnect, account change or server restart. Older automatic preferences cannot enable it. An upload already sent may finish.
- **Backup contents** come from conversations assigned to the confirmed Garrett account. The R2 bucket can receive readable messages, context, summaries, plans and file records. Separate memory files, event streams, work directories, scheduled runs, task definitions and chats with missing or different owners are excluded from new uploads. Chat content itself can contain personal information and secrets. Older objects remain in the bucket.
- **Images** attached in ordinary chats can remain in the workspace and search index. Local OCR text can enter hosted prompts. Automatic fallback to sending the full image for transcription requires `GARRETT_ALLOW_REMOTE_VISION=1`. This setting covers the OCR fallback only. Tools and explicit uploads can move files independently.
- **Sentinel** starts with model case sharing off, including on upgrades from the old default. The separate setting can authorize the hosted model to read cases and judge paused programs. Review the action described in Settings before enabling it.
- **Tray notifications** start off for new profiles. When enabled, the tray uses a generic message. Detailed alerts still appear inside the app.
- The **network listener** defaults to this computer. `NL_BIND=0.0.0.0` explicitly enables LAN listening. An enabled tunnel can expose the app separately. Desktop and CLI connections for the app API reject remote HTTP targets.
- **Server-wide dataset recording** is disabled, even with an old recording marker. Earlier datasets and replay files are left in place.

## What deletion and sign-out do

**Delete** in the desktop removes the selected local transcript and archive, their sealed copies and the corresponding server conversation history when both removals succeed. Deleting a main chat includes its branches. A server deletion can refuse active work. Check any incomplete-removal notice. Deleting through the web console targets the server copy and may leave separate desktop files. A deleted imported conversation leaves a digest of its remote ID to prevent re-import. It does not delete the hosted chat.

**Sign out** clears cached account and data-key state and asks the server to encrypt eligible inactive chat files in the background. The desktop waits for a confirmed account before listing previous conversations. The service must previously have supplied an account key, and the local ownership ledger must identify the chat. Live turns, recent workspace writes, missing keys, conflicting copies, file errors or a closed app can leave plaintext. Filenames remain readable. The service supplies the key material.

Neither action removes separate saved memories, search databases, user work files, scheduled tasks, logs, backups, old recordings, hosted billing records or copies held by other services. There is no whole-profile erasure guarantee. Older unowned chats can be assigned to the first confirmed account. Keep distinct people in separate OS accounts and profile directories. A shared profile is unsuitable for sensitive multi-user work.

## Credentials and files

- The model-facing credential retrieval tool is disabled. Recognized credentials, claim links and verification codes are withheld from durable recall. Detection is heuristic. Ordinary prompts, files, command output and tools can still expose sensitive data. Avoid pasting secrets into chat.
- Windows desktop provider keys and GitHub tokens use [Windows user-scoped data protection](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata). Legacy entries migrate on successful load. Other platforms use owner-only files for these values. The OS user and processes with that user's privileges remain trusted.
- Local access keys, previously saved credentials and explicitly configured API tokens can exist in profile files. A profile backup may carry them. Keep the data directory out of shared or synced locations. Migration cannot recall old copies. Review and rotate previously exposed credentials.
- Ordinary inference can use transient files during a call. Cleanup after normal completion, error or stop cannot guarantee recovery from crashes, OS snapshots or backups. Raw request replay retention is disabled for new calls.

## Verification before distribution

Run the built binary against the synthetic local servers. The test uses a temporary profile and dummy credentials, with no live model account.

```sh
node --check web/public/app.js
node scripts/test-privacy.cjs path/to/garrett
node scripts/test-privacy-server.cjs path/to/garrett path/to/neuron
```

The [server test](../scripts/test-privacy-server.cjs) copies the app and its native engine into a disposable install. It checks local sign-in, refusals, import and backup defaults, the inactive recorder and scoped deletion. The CLI smoke test inspects the exact local request fields, context reset, absent model authorization, refusal of redirects and malformed input, unavailable-model behavior, empty local profile and temporary relay authentication. Zig tests cover route authorization, recording, ownership, sealing, import revocation, R2 selection, credential storage, memory and deletion. See [the CLI smoke test](../scripts/test-privacy.cjs), [local chat](../src/private_chat.zig), [temporary relay](../src/config/garrett_model.zig), [web imports](../src/config/garrett_chats.zig) and [R2 backup](../src/config/cf_r2.zig).

Keep these release checks open until there is independent evidence for each one.

1. Verify installed builds on Windows, macOS and Linux with a real offline model. Trace outbound connections and writes using synthetic inputs. Repeat with network unavailable, a stopped model, interruptions and abrupt process exit.
2. Test sign-out during streaming, account switches, mixed legacy profiles, interrupted encryption, locked files and deletion with a real restart. Verify what remains in search, memory, notifications, backups and logs.
3. With disposable, authorized accounts, verify the live hosted path, usage records, provider retention and training terms, logs, backup lifecycle and deletion. Check the real R2 destination and verify that a different account's data is absent.
4. Review installers, tunnels, update behavior and all enabled integrations on the final combined revision. Require separate, documented evidence before describing any wider workflow as anonymous or guaranteeing zero retention.
