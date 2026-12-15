# Garrett workflow checks

Start each pass with a user's goal. Walk from the first screen through the outcome, including a mistake and recovery. Check whether someone can find the next action, tell what changed, and return later without losing work. Reproduce friction before fixing it, then repeat the same steps. Match the initialized desktop app's controls and existing Garrett names. Leave the palettes, CSS, inline styles and brand assets unchanged. Public tunneling through an Agent Garrett endpoint is deferred.

## Local test setup

Run the browser suite against a fresh build. It starts a private copy of the executable and the memory engine on a temporary loopback port, creates disposable accounts, and removes the test profile on exit. Each browser case gets a new context. The suite blocks external page requests. It never needs a production account, a model key, or a payment method.

The browser suite uses Node 22 or newer, Playwright Core and a local Chrome installation. Set `GARRETT_TEST_BROWSER=msedge` to exercise Edge instead. These PowerShell commands assume Zig 0.16 is on the path and `bin/neuron.exe` is available.

```powershell
$prefix = Join-Path $env:TEMP "garrett-workflow-build"
zig build -Dapp=false --prefix $prefix
npm.cmd install --prefix $prefix --ignore-scripts --no-audit --no-fund playwright-core@1.66.0
$env:NODE_PATH = Join-Path $prefix "node_modules"
$env:GARRETT_TEST_EXE = Join-Path $prefix "bin\garrett.exe"
node --test --test-reporter=spec scripts/test-workflows.cjs
```

To exercise self-registration, run a separate pass with the option below. It changes only the disposable server, which listens on loopback. The normal run verifies that registration is closed.

```powershell
$env:GARRETT_TEST_REGISTRATION = "1"
try {
    node --test --test-reporter=spec --test-name-pattern="local registration" scripts/test-workflows.cjs
} finally {
    Remove-Item -LiteralPath Env:\GARRETT_TEST_REGISTRATION
}
```

The server embeds the console JavaScript, CSS and HTML at build time. Rebuild after changing these files. The extension fixture loads its files from the checkout. Run `scripts\check.ps1 -Full` separately for the native build, server tests, desktop tests and Linux compilation.

## Coverage by workflow

| Journey | What the checks exercise | Further verification |
| --- | --- | --- |
| Local login and roles | Open and closed registration, keyboard correction, reload, retry, expiry and switching accounts across tabs | Password managers, sleep and screen reader announcements |
| Desk > Settings > App | Create a login, review host status, suspend and restore access and change registration without clearing a partially filled browser form | Large directories, concurrent administrators and renewal of a real host sign-in |
| Garrett names and sign-in | Browser title, installed app name, icon, Light and Dark labels, offline cache replacement, small screens and accessible controls | Operating system shortcut after updating an installation |
| Desktop sign-in | Local OAuth parsing, pending flows and account ownership in Zig tests | Browser consent, callback, renewal, account switching on a real test tenant |
| Chat | Drafts, images, keyboard navigation, retrying history, interrupted replies, steering, Stop and deletion. Follow two simultaneous simulated replies across related chats, return through Main and reopen saved answers after restart | Long conversations, real device sleep, switching during a pending first send and interruption while a tool is running |
| Conversation files | Open, preview, copy, return, refresh, download and recover from failed reads. Switch chats or sign out during a pending download. Read the same file from an unsent sub-chat | Files changing on disk during a download and physical phone testing |
| Desk and browser | Browser opens directly in chat. New chat uses the Desk heading and description. Theme selection persists across reloads. Saved provider settings and previous tabs have no effect. | Compare both layouts with a long email, multiple chats and larger text |
| Plans and credits | Desk supplies the hosted model and pays for browser requests. A signed-out host leaves the draft and attachment in place. Local logins cannot start a checkout on the host account. | Confirm renewal and usage with a dedicated test account |
| Scheduled tasks | CLI and API creation, validation, pause, edit, resume and deletion. Scheduled transcripts stay out of the browser chat list. | Clock changes, missed runs, simultaneous edits and restart with an in-progress task |
| Browser layout | Check horizontal overflow in both themes across phone, tablet and desktop widths | Keyboard focus, touch controls, vertical clipping and long translated text |
| Browser link | Popup and worker source in Chrome with simulated extension APIs and transport. Checks invalid ports, failed connection, pause, resume, disconnect, wake and restart | Installed extension in an isolated profile with a disposable browser tab |
| Swarms and Hub | Managed in Desk | Check cancellation and reconnect without external work |
| Distribution | Native build and existing installer and updater tests | Fresh install, migration, repair and rollback on disposable Windows, macOS and Linux machines |

Treat each parameter combination as a check within a journey. Keep the next run focused on the unverified steps, add a regression case when a fault is reproduced, and record any manual or external dependencies separately.

## Accessibility follow-up

On a phone-sized screen, sign in with the keyboard. Correct a password error and verify that the email is preserved. Open the conversation list, choose a chat, open Files and return with Escape. Check that focus stays on a visible control. Confirm announcements with a screen reader.

## Local account walkthroughs

### Settings > App in Desk

Sign in once under **Settings > Agent Garrett** on the host. Under **Settings > App**, choose **Open app** to open the browser. The browser asks each person for a local login and opens chat. Desk supplies the model and usage allowance. Only the theme can be chosen in the browser.

| Walkthrough | Expected result |
| --- | --- |
| Select **New login**, enter the email, press Tab, enter a password and press Enter. Sign in through the local Web App. | Desk creates a local login and clears the password. No email, subscription or shared model credential is issued. Logins lists the new user first. |
| Select **Suspend**, cancel, repeat and confirm. Reload the browser. Restore the login and sign in again. | Cancel leaves access intact. Suspension ends sessions and pauses active swarms. Restoring access permits a fresh login. The administrator cannot suspend their own account. |
| Start typing an email in the browser. In Desk, choose **Registration > Open registration > Allow registration**. Return to the browser. | Register appears without clearing either field. Requests with proxy headers cannot use this local registration window. |
| Register a user and restart the local server. Try the same login again. | Registration opened from Desk closes when the server stops. Created accounts persist. When NL_OPEN_REGISTRATION is enabled on the server, Desk reports that setting as managed. |
| Open **Host**, then sign in through the browser as the new user. | Desk shows one connection status for everyone. The browser opens chat without asking for another sign-in. A member's files and conversations stay separate from the host's. |
| Try to send a message with a test host that is signed out. | The message identifies the missing host sign-in. The original draft and attachment remain ready to retry. No empty conversation is created. |
| Compare **Logins**, **Registration** and **Host** at wide and narrow widths. | At narrower widths the form fields and login details stack. Navigation wraps and all actions remain available by scrolling. |

### Desk and browser together

On December 15 the isolated Windows build opened **Settings > App**. A test driver exercised the native keyboard controls and command poller, entered disposable credentials and checked that the password was cleared. In Chrome the new member signed in, lost access on returning from a suspension and signed in again after restoration. Cancel left access unchanged. Registration opened and closed without leaving the browser. Restarting the private server closed temporary registration and preserved the new login.

The same build used a simulated OAuth provider and model on loopback. The browser member received an answer while signed out of their own hosted account. The host could not see the member's chat in its own history. The **Host** panel identified the host's allowance and credits. This build has one Desk connection and separate local histories. Its **App** panel no longer includes the disabled public tunnel preview. No public endpoint was created or tested.

### Recovering chat history and unsent work

On 2026-12-15 the rebuilt Windows preview passed all 62 workflow checks in Chrome and all 62 in Edge. The suite includes the three regressions below, simulated provider responses, extension component checks and a CLI round trip.

| Walkthrough | Observed problem and verified outcome |
| --- | --- |
| Send in two saved sub-chats, leave an image and partial follow-up in one, switch through Main and interrupt the first reply | The earlier response disappeared behind “Preparing your reply…”. Each chat now resumes with its own partial text and position. The first reply continues without duplication. The second can finish while offscreen. Their drafts stay separate. |
| Interrupt the conversation list on reload, retry while the server is still unavailable and retry again with Enter | The console used to show an empty history. It now offers **Retry loading chats**. Focus stays on Retry through a failure and moves to the first conversation on success. An in-progress draft and attachment survive. |
| Type a new request, attach an image and open a saved chat. Start another new chat and simulate a rejected first send | The drafts previously became unreachable. **Resume draft** in the conversation list now returns to either unsent message. The image stays with the original. Signing out clears both. |

The sub-chat check simulates model events and writes fixture messages to the disposable server. It uses real history reads. Separate 390-pixel walkthroughs in Chrome and Edge restarted that server, signed back in and reopened both saved answers. Drafts stay in page memory and disappear on reload, tab closure or explicit sign-out. The list and recovery controls were also inspected at 320 × 568 and 1060 × 606. Listening with a screen reader and exercising physical device sleep remain open.

## Earlier browser verification

The following notes record earlier builds. References to browser tabs, individual provider connections and the tunnel preview describe those builds. Use the workflow table above for the current scope.

### Browser login and roles

On 2026-12-15 the rebuilt console passed all 25 local scenarios in Chrome and Edge. Each browser also passed a separate run with self-registration enabled. These results include simulated service responses and component checks.

| Steps | Observed problem and verified outcome |
| --- | --- |
| Enter the wrong password, correct it with the keyboard and continue | The form used to clear both fields and say “unauthorized”. It keeps the email, clears the rejected password, associates the message with Password and moves focus to the selected tab after sign-in. |
| Visit a server with registration enabled, correct a mistyped email, register, log in, reload and sign out | Registration respects the form's email validation. The new account can reach Settings and has no Admin controls. |
| Simulate an unreachable server, a delayed reply, throttling and a missing session cookie | Login retains input after a network error and blocks duplicate submissions. At 320 × 568 with 125% text the error previously extended below the viewport. Now the full message scrolls into view. |
| Type a multiline draft, attach an image, end the disposable session and open Tasks | Previously the console discarded the draft. Logging back in with the same account in the same tab returns to Tasks. Returning to Chat restores the draft and image. |
| Simulate a session rejection during Send | Text, indentation and the attachment return to the composer. The console does not resend automatically. |
| Simulate a session expiring while a reply is underway on a phone | After signing back in, the same conversation shows the completed answer, the follow-up stays in the composer and the Stop control is gone. |
| Switch users after expiry or sign out during an outstanding account check | Another account never sees the draft. Explicit sign-out discards it. A late rejection from the old session no longer signs out a newer one. |
| Simulate a lost connection during sign-out in Settings | The console used to claim success even though reloading opened the previous account. It now hides the workspace, warns that the session may remain active and focuses Retry sign out. After retrying successfully, reload shows the sign-in form. |

Recovery keeps chat drafts in the current page's memory until the next successful sign-in. Reloading or closing the page loses them. These checks use local accounts and controlled browser responses. They verify focus and accessible descriptions without listening to a screen reader.

### Shared browser sessions

Sign in as a local administrator and open a second tab in the same browser profile. Type a draft and attach an image in the second tab. Sign out in the first tab and sign in as a new regular user. The second tab previously kept the administrator's address, controls, draft and image on screen even after the cookie changed.

| Walkthrough | Verified outcome |
| --- | --- |
| Sign out in the first tab, then sign in as another user | The second tab clears the workspace, explains the sign-out and focuses Email. Use **Open current workspace** to continue under the new account. No administrator controls, draft or attachment reappear. Signing back in as the administrator also opens an empty composer. |
| Return to the second tab at 320 × 568 with 125% text | The message and **Open current workspace** fit on screen. Tab from Email through Password and Sign in to the new action. Press Enter to reopen the workspace. |
| Hold the first account response during startup or sign-in and sign out from the other tab | The delayed reply used to briefly display the administrator's workspace again. The signed-out screen now stays in place. |
| Remove the disposable session cookie, return to both tabs and sign back in as the same user | After an interrupted session check, retry with Enter. Only the original tab recovers its unsent text and image. The draft stays out of browser storage. |
| Disable BroadcastChannel and interrupt a sign-out request | Both tabs hide the workspace. Retry from the second tab to confirm sign-out in both. The fallback sends only an event name and timestamp through local storage. |
| Switch the session without a tab notification, then try Sign out or open Swarm from the old page | The local server rejects the mismatched request. The new session stays active. A simulated page restore also prompts the user to reopen the current workspace. |
| Start a paused task, switch the session without a notification, then choose Create | The server rejects the save. Reopening the regular user's workspace shows the administrator restriction. Signing back in as the administrator confirms no task was added. |
| Open Events in Swarm, leave for Chat, return and open Events again, then sign out elsewhere | Both event feeds close. The list and event source were simulated. No worker ran. |

On 2026-12-15 the Windows build passed all 65 workflow checks in Chrome and all 65 in Edge. Both browsers passed three further checks with registration enabled by the server. These totals include browser walkthroughs, simulated services, component checks and a CLI round trip. The shared sessions used two pages in one isolated browser profile. Slow replies and connection failures were simulated against the local server.

A separate test used the instrumented Desk controls and command poller with the rebuilt server. Creation, suspension, restoration and closing registration all worked in the browser. After restarting the private server, the registration window was closed and the new login still worked. The Desk preview showed the disabled public route and tunnel controls. No tunnel was provisioned. Physical device sleep, password managers and screen reader output remain unchecked.

The current App panel reports one host connection. The browser no longer displays account setup or tunnel controls.

## Interrupted chat walkthroughs

On 2026-12-15 all 34 scenarios passed locally in both Chrome and Edge after rebuilding the console. At 320 × 568 with 125% text, the retry notice, draft, Post and Stop stayed visible. The browser accessibility tree exposed the notice as a status and the controls by name. Actual screen reader speech remains unverified.

The browser talks to a temporary local server for login and navigation. A test fixture provides the model replies and event stream, including delayed, rejected and interrupted responses. It uses the local service's UTF-8 byte offsets. No model or hosted account is needed.

| Walkthrough | Finding and correction |
| --- | --- |
| Send a message on a phone, return to the chat list with the keyboard and reopen the active chat | Keyboard focus previously landed on the page body. It now moves to Back and the live reply remains visible. |
| Lose the connection after the first word, type a follow-up, visit Tasks, return offline and reconnect | The status used to say “In progress” and the first words disappeared. The console announces a retry, preserves the partial reply and reads the missing events once. The follow-up remains unsent. |
| Open a chat with history and interrupt the first request for the stream position | The previous answer and requests appeared twice. The console retries the position lookup and leaves the saved messages in place. |
| Finish a reply while reopening the chat or split a multibyte character between event pages | The console checks saved history when the stream is quiet and resumes at the exact byte after the last complete line. |
| Submit a follow-up during a network failure | The composer regains the original multiline text including indentation. The undelivered message disappears from the transcript. |
| Stop, navigate away and return before confirmation, then lose the final event | Another stop or follow-up cannot be submitted while Stop is pending. The saved answer replaces the partial reply when the server confirms the turn ended. A failed or unconfirmed stop can be retried. |
| Remove a chat during streaming | The console stops retrying a missing chat. The existing Try again action is keyboard accessible and the user can copy or recover their draft. |

Only the most recently interrupted live reply is retained in the page when leaving Chat. Reloading the browser loads saved messages. Partial text that the server has not saved may be lost on a full reload.

## Conversation file walkthroughs

The fixture adds harmless conversations and output files to a disposable local account. The browser opens them from the chat list, uses the local server's file endpoints and saves downloads to a temporary browser directory. Controlled delays and service errors exercise interruptions. Clipboard writes stay inside the test page.

| Steps | What changed |
| --- | --- |
| Open Files on an empty chat workspace, refresh after a file appears, open it and press Escape twice | Refresh stays available. An empty file has an explicit message. Focus returns to the selected file, then to the Files button. The unsent chat draft stays in place. |
| Preview a nested Markdown file containing a code fence, copy it, download it, visit Tasks and return | The preview used to split the source at the embedded fence. It now presents one block and copies the original text. The download retains the accented filename and bytes. Each download link names its file. |
| Open a binary file or a file over the 2 MB console limit | Binary files offer a download with the original bytes. Large files explain the limit before an attempted download. Smaller files remain available individually. |
| Interrupt the list, preview, individual download or archive and retry | Failed reads give recovery guidance. The list and preview have keyboard-accessible retry buttons. Failed downloads leave the original controls available and produce no partial archive. |
| Open a different file or chat while a preview is delayed | An old preview used to replace the current one, pairing the wrong contents with a download link. The console now discards the late reply. |
| Start Download all and switch to a second chat with identically named files | One ZIP used to contain files from both chats under the second chat's name. The ZIP now uses the original conversation for every read and its filename. The test verifies the request paths, archive entries, bytes and checksums. |
| Sign out during a delayed archive request and sign back in | The unfinished archive is discarded. No further files are fetched for it. |
| Tap a file near the bottom of a partial list on a 320 × 640 viewport, return, download the visible set and reopen Files | Back preserves scroll position and focus. A truncated list says “Download shown” and its ZIP contains only the listed files. Reopening fetches a new list. |
| Close Files while loading, immediately reopen it, then try an oversized ZIP | A stale list cannot replace the reopened list. The 32 MB archive limit is explained before fetching any file data when the listing already exceeds it. |

The partial list and oversized archive use simulated listing metadata. The 2 MB per-file check uses a real local file one byte over the limit. The phone preview was checked at 320 × 640 with 125% text. Touch input was emulated. Actual screen reader speech and physical phone behavior still need verification.

## Comparing the web console with the desktop app

On 2026-12-15 the rebuilt local server passed all 52 scenarios in Chrome and all 52 in Edge. These include browser walkthroughs, simulated interruptions, extension checks and a CLI round trip. An earlier Edge run timed out at sign-in before reaching the oversized-file check. The final full run and the download checks passed in both browsers. Both official palettes matched the corresponding 16 desktop values.

The reference came from a temporary build of the desktop renderer using sample messages and files at 1366 × 820. Its first capture skipped startup and showed the old Light palette. The comparison was repeated after calling the same theme initializer the application uses and cycling the desktop theme. No installed profile, network workers or updater were involved. This checks rendering. It does not exercise native input or sign-in.

| Walkthrough | Observed behavior and verification |
| --- | --- |
| Open sign-in, enter Chat, change appearance from the toolbar and Settings, then reload | The first matching palette used to be the old Light or dark entry. The console now starts from the existing `garrett-light` and `garrett-dark` IDs. The browser check compares all 16 colors and the monospace flag with the public catalog. The title and messages use the desktop names. |
| Restore a previous choice when the catalog fails or arrives late | A saved Garrett choice survives an unavailable catalog. Legacy light, dark and Matrix IDs resolve to the corresponding desktop mode. A delayed simulated custom theme keeps its saved ID. |
| Switch between Chat, Metrics and Files, hide and restore Activity, narrow the window, then reopen Chat | The composer keeps the unsent draft. A failed metrics request can be retried. Metrics labels the dashboard totals across conversations. The file list remains alongside the preview on wide screens and returns with Back on a phone. |
| Open the first sub-chat in an existing conversation | The original web action appeared only after a sub-chat already existed. The desktop shortcut now works from Main. New sub-chats share files, keep separate drafts and reserve their slot while an unsent draft exists. A draft is held in this page's memory. |
| Reopen a saved sub-chat, collapse its group, cancel deletion and then confirm | The group can close while its sub-chat is selected. Removing just the sub-chat returns to Main. The warning for Main mentions all sub-chats and explains which records may remain. Reload confirms the saved sub-chat is gone. |
| Switch the left pane to Tasks and open a run from a phone | The transcript opens in Chat. Back selects the same run. The right pane shows upcoming tasks on wide screens. Simulated permission failures on both panes explain the administrator requirement. |
| Use Make a task, cancel, repeat, choose Start paused and create | The draft starts with the title, first request and last saved reply. Cancel returns to the original unsent chat text with zero schedule submissions. A deliberate Create submits once. The paused task survives reload. |
| Fit five sub-chats at 320 × 568 and 125% text | The wide status text previously crowded the name. The compact control opens the full server status. All five slots stay reachable and the add action is hidden at the limit. |

Remaining visual differences include the web console's existing rounded controls, font sizes and spacing. Compare the same chat at 1366 × 820 with either Garrett palette to reproduce them. The CSS and palette definitions remain untouched. The native shell and local memory are desktop features. Browser downloads replace opening a local folder.

Next, check switching chats before the first send returns, followed by lengthy replies and interrupted tools. Continue with Desk's Dashboard, Tasks, Swarm and Settings workflows.
