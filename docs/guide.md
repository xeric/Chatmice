# Configuration guide

Start with [installation and first model setup](../README.md#get-started).
This guide covers optional configuration, project tools, and local builds.

## Providers and models

In **Settings → Providers**, open a provider to edit its endpoint, credentials, and models.
Choose the **Wire API** your service implements; a familiar model name does not imply a compatible API.
Use **Fetch from API** to list models, or **Add Model** to enter an exact supported ID, then click **Done**.
API access, billing, and model availability are controlled by your provider.

| Service | Configuration |
| --- | --- |
| OpenAI | Use the OpenAI preset and **Responses (OpenAI)** for the Responses API. |
| OpenAI-compatible endpoint | Choose **Custom Provider…** and **Chat Completions (OpenAI Compatible)**, with the service's API base URL, commonly ending in `/v1`. |
| Anthropic / Gemini | Use the matching preset and native wire API rather than assuming OpenAI compatibility. |
| Ollama | The Ollama preset uses its native local endpoint, `http://localhost:11434/api/chat`. For Ollama's separate compatibility API, use Chat Completions and `http://127.0.0.1:11434/v1` instead. |

Responses accepts an API base URL ending in `/v1` or the full `/v1/responses` endpoint.
For other services, start with the matching preset and your provider's documented URL.
Do not append `/chat/completions` to the **API Base URL** for a Chat Completions setup.

Obtain credentials from your provider: [OpenAI](https://platform.openai.com/api-keys),
[Anthropic](https://console.anthropic.com/), [Google AI](https://aistudio.google.com/apikey),
[xAI](https://console.x.ai/), or [OpenRouter](https://openrouter.ai/keys).
Never post API keys in issues or screenshots.

### Custom HTTP headers

Use **Custom HTTP Headers**, one `Header-Name: value` per line, then click **Done**.
Names are case-insensitive; custom values override defaults, including `Authorization`.
Duplicate names, invalid names, and control characters are rejected.
Headers apply to provider requests, including model fetching, testing, tools, and context compaction.
Values are stored in Keychain rather than ordinary configuration backups.
Only send credentials to endpoints you trust.

### Model capabilities and context limits

Click the sliders button beside a configured model to open **Model Configuration**.
You can set a context-window override of at least 1,024 tokens and choose
**Automatic / Supported / Not Supported** for vision, files/PDF, audio input, and Thinking.
Overrides apply only to that model on that provider. Click **Save**, then **Done** in the provider editor.
**Reset to Automatic** clears the overrides.

Use the model's real context limit. Increasing a setting does not increase server capacity,
and enabling a capability does not make an unsupported model accept it.
**Test Connection** can make model/capability requests that incur provider charges;
a catalog entry alone does not establish support for attachments or tools.

The context indicator shows usage and its source; `≈` marks an estimate.
When context needs compaction, Chatmice summarizes older material into a saved checkpoint and retains
recent messages for the next request. Original messages remain in chat history, but the model receives
the compacted view. Review important details rather than assuming a summary preserves everything.
During an active tool run, compaction also checks completed results for a repeated, unproductive loop.
Productive work can continue beyond ten tool rounds; there is no fixed ten-round cutoff.
If the run is stopped for repetition, the chat shows an explicit explanation of the observed loop.
Search-mode changes are serialized on the main actor to prevent a UI deadlock during tool-enabled requests.

### Text-to-image generation

Choose **Add Provider… → OpenAI Image Generations**, or select
**Image Generations (OpenAI / GPT Image)** as the wire API.
Enter the exact image model ID your endpoint supports.
Both an API base URL and a full `/v1/images/generations` URL are accepted.
The endpoint must expose the Images API; listing an image model is not enough.

This dedicated protocol sends **only the current user text** as the image prompt.
It does not send prior conversation text, assistant/persona instructions, tools, or search.
Input images, edits, document files, and audio are not supported by this protocol.
Returned base64 images are saved and displayed in the conversation.
Its **Test Connection** checks the model catalog without generating an image;
this does not prove that the account has permission to generate one.
Other APIs' image-generation features depend on their provider and model support.

## Workspaces and instructions

Create a workspace from the chevron beside **New Chat**, name it, and select an existing local folder.
Its `+` starts a chat there. The file panel follows the selected workspace.
Type `@` to search for a file or directory; use **↑/↓** and **Return** to insert a reference,
or **Esc** to dismiss the suggestions. You can also drag from the workspace file tree into the input.

Place a UTF-8 `AGENTS.md` in the workspace root for shared project instructions.
It is reread for subsequent requests and appended to the selected assistant's system prompt.
Only the root file is loaded, not parent or nested instruction files.
Its contents are sent to the model. Temporary Chats does not load it.

Use the workspace's **… → Edit…** menu to change its name or folder.
Changing folders affects later tool requests; it does not move your files.
**Delete…** removes the workspace and its chats, but leaves the local folder untouched.
Back up conversations you need before deleting a workspace.

## Skills, MCP, and tool selection

**Settings → Tools → Enable Tools** is the master switch.
Enable individual built-in capabilities there and choose the **Default Tool List** for new chats.
Each chat's **Tools** menu can override its selection, including individual skills and MCP servers.
Availability and selection both matter: enabling File Tool globally does not select it in every chat.

In **Settings → AI Assistants**, create a named persona with a reusable system prompt.
Use the icon beside the conversation title to preview the prompt or choose another assistant.
Personas are instructions to the model, not an additional security boundary.

In **Settings → Skills**, browse the store or use **Import → Import File…** to select a UTF-8
Markdown/text file or a ZIP containing one or more `SKILL.md` bundles and their supporting files.
Use **Import → Paste Text…** to paste instructions and enter a skill name; a frontmatter `name`
takes precedence. Imported skills are enabled automatically. Existing skills are never overwritten:
rename a conflicting skill or uninstall it before importing again.
Choose **Open Skills Folder** to manage local bundles directly. Each bundle has its own folder
containing `SKILL.md`; enabled skill descriptions are available to the assistant,
which can read the complete instructions when needed.
Only install trusted skills and review any scripts or commands they recommend.
A skill is not a separately isolated app.

### MCP connections and OAuth

In **Settings → MCP Servers**, add either a **Local (stdio)** command with its arguments/environment,
or a remote **HTTP/SSE** endpoint. Install the runtime required by any local server yourself.
Local server commands run on your Mac outside Chatmice's Bash/Python sandbox profiles.
Check the connection status and discovered tools, then select only the servers a conversation needs.

For remote OAuth servers:

1. Enter the server URL and enable **OAuth 2.0**. Chatmice attempts authorization discovery.
2. If metadata configuration is available, use it; an explicit configuration URL can be validated with
   **Validate Configuration**. Otherwise choose **Manual Configuration** and enter the server's details.
3. For **Authorization Code + PKCE**, use the registered callback: `chatmice://oauth/callback`,
   or a loopback HTTP address with an explicit port from 1024–65535 and a callback path.
   The configured loopback port must be available.
4. Save, then use **Sign In** to authorize in the browser. Return to Chatmice and wait for the connection
   and tool discovery to finish; receiving a browser callback alone does not mean the server is ready.

**Client Credentials** instead uses the configured client ID/secret without browser authorization.
OAuth endpoints require HTTPS except loopback HTTP. Enter secrets in secure form fields, not Raw JSON.
Secrets and access/refresh tokens are kept in Keychain.
**Sign Out** disconnects and removes stored tokens; it does not revoke the remote browser session,
and it retains server configuration and the client secret. Client-credentials grants can reacquire tokens.

### Execution and desktop permissions

Bash and Python 3 share the **Execution Approval** policy in **Settings → Tools**:
**Always Ask**, **This Session**, or **Always Allow**. Session approval lasts until Chatmice quits.
The policy also affects other built-in actions that request approval, including file writes and desktop input.
Do not assume every tool call will prompt after you allow a session or automatic execution.

Bash permits networking; Python's subprocess sandbox denies it. Both permit workspace writes and
reads from system/toolchain locations. Python needs an installed `python3` interpreter.
These profiles do not isolate the whole app, local MCP servers, or the real desktop.

Computer Use is off by default. Enable it only when needed, select it for the chat, and grant
**Screen Recording** for main-display capture and **Accessibility** for mouse/keyboard control.
The Tools page links to the relevant macOS settings; restart Chatmice after granting Screen Recording.
Desktop actions affect real apps, and screenshots can disclose unrelated windows to the model provider.
Current input primitives are coordinate clicks, text typing, and Return/Tab/Space/Delete/Escape/arrow keys.
Fuller CUA integration and extended sandboxing are future directions, not current guarantees.

## Local builds and iCloud

Use Xcode 26 or later with the macOS SDK; the app can run on macOS 15 or later.
Open `Chatmice.xcodeproj`, let Swift packages resolve, select **Chatmice → My Mac**, and use **Debug**.
Choose your own signing team or configure **Sign to Run Locally** with the no-iCloud entitlements.
Do not reuse the repository maintainer's signing identity or CloudKit container for your own distribution.

To compile without signing from the repository root:

```bash
xcodebuild -project Chatmice.xcodeproj -scheme Chatmice \
  -configuration Debug \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO \
  build
```

This creates an unsigned development build; it is not a signed/notarized distributable.
For a locally signed runnable app, configure signing in Xcode.
The Debug target already selects `Chatmice/Chatmice-no-icloud.entitlements`.
Current release packaging also defaults to the no-iCloud entitlements, so a Release configuration alone
is not proof that an installed build supports sync.

For your own iCloud-enabled build:

1. Register your own bundle ID and CloudKit container in your Apple Developer account.
2. Enable the target's iCloud/CloudKit capability with that container and use matching signing entitlements.
3. Update `CloudKitContainerIdentifier` in `Chatmice/Info.plist` to your container ID.
4. Remove `DISABLE_ICLOUD` from Active Compilation Conditions if your build configuration defines it.
5. Ensure your packaging/signing step retains those entitlements; the release script's
   `RELEASE_ENTITLEMENTS` setting must point to your matching entitlements file.

The sync controls appear only when the signed app is entitled to the configured container.
On an eligible build, **Settings → General → iCloud Sync** controls optional syncing and requires a restart.
Chat data/configuration uses CloudKit; API-key syncing uses iCloud Keychain.
Review Apple's account and privacy settings before enabling it.
