<div align="center">
  <img width="192" height="192" alt="Chatmice app icon" src="docs/images/chatmice-app-icon.png" />
</div>
<h1 align="center">Chatmice</h1>

<a href="#"><img alt="GitHub top language" src="https://img.shields.io/github/languages/top/xeric/Chatmice"></a> <a href="#"><img alt="GitHub code size in bytes" src="https://img.shields.io/github/languages/code-size/xeric/Chatmice"></a> <a href="https://github.com/xeric/Chatmice/actions/workflows/swift-xcode.yml"><img alt="GitHub Workflow Status" src="https://img.shields.io/github/actions/workflow/status/xeric/Chatmice/swift-xcode.yml"></a> <a href="https://github.com/xeric/Chatmice/blob/main/LICENSE.md"><img alt="GitHub" src="https://img.shields.io/github/license/xeric/Chatmice"></a>
<a href="https://github.com/xeric/Chatmice/releases/latest"><img alt="GitHub all releases" src="https://img.shields.io/github/downloads/xeric/Chatmice/total"></a>

<p align="center"><strong>Your models. Your projects. A native Mac workspace.</strong></p>
<p align="center">
  <a href="https://github.com/xeric/Chatmice/releases/latest">Download for macOS</a> ·
  <a href="#get-started">Get started</a> ·
  <a href="docs/guide.md">Configuration guide</a> ·
  <a href="https://github.com/xeric/Chatmice/issues">Feedback</a>
</p>

Chatmice is a native macOS AI chat and agent client built with SwiftUI and AppKit.
Connect cloud APIs, local models, or your own compatible endpoint in one place.
Start with a conversation, then add project files, reusable assistants, and tools when you need them.

The interface is designed for responsive, everyday Mac use: streamed replies, native text selection,
and familiar window controls. Model response time still depends on your provider, model, and hardware.

<p align="center">
  <img width="1152" alt="Chatmice native conversation window with demonstration data" src="docs/images/chatmice-chat.webp" />
</p>

Screenshots use demonstration data.

## Get started

### Download and install

**Requires macOS 15 Sequoia or later. Apple silicon and Intel Macs are supported.**

1. Open the [latest release](https://github.com/xeric/Chatmice/releases/latest) and download the **`.dmg`** asset.
2. Open the disk image and drag **Chatmice** into **Applications**.
3. Eject the disk image, then launch Chatmice from Applications.

Prefer a ZIP? Download the **`.zip`** asset, extract it, and move Chatmice to Applications.
Use the app download rather than GitHub's **Source code** archives.
For subsequent updates, choose **Chatmice → Check for Updates…** or download a newer release.

### Connect your first model

1. Open **Chatmice → Settings… → Providers** (`⌘,`).
2. Edit a listed provider or choose **Add Provider…** and select a preset.
3. Enter your **API Key** and confirm the **API Base URL** and **Wire API** for your service.
4. Choose **Fetch from API**, or use **Add Model** to enter an exact model ID your endpoint supports.
5. Click **Done**, start a **New Chat**, select the model in the conversation header, and send a message.

Cloud providers generally require their own API account and billing; a consumer chat subscription
does not necessarily include API access. Chatmice does not supply model credits.
**Test Connection** is optional and may send billable model/capability requests.
Gemini audio and vision tests send inline media in the same format as chat attachments and verify
the final answer, excluding thought summaries. After upgrading, rerun **Test Models** to refresh
previous results; manual capability overrides remain unchanged.

Supported choices include OpenAI, Anthropic, Google Gemini, xAI, DeepSeek, OpenRouter,
and custom OpenAI-compatible services. Match the wire protocol to the endpoint—not just the model name.
For example, a Chat Completions-compatible service normally uses a base URL such as
`https://your-provider.example/v1` with **Chat Completions (OpenAI Compatible)**.

### Use a local model with Ollama

1. Install and start [Ollama](https://ollama.com/).
2. Download a model in Terminal, for example: `ollama pull llama3.2`.
3. In **Settings → Providers → Add Provider… → Ollama**, keep the preset's local address
   (`http://localhost:11434/api/chat`) and add the model ID you downloaded.
4. Save with **Done**, then select that model in a chat. A local Ollama server does not need a cloud API key.

Local model requirements depend on the model you choose; macOS compatibility alone does not guarantee
that a particular model will fit in memory or run well.

## Everyday conversations

- **A native reading experience.** Selectable Markdown, highlighted code, tables, and mathematical notation;
  light/dark appearance and adjustable typography.
- **More than text.** Image, document/PDF, and audio input where supported by the selected model and API.
  Image generation is available through supported APIs, including a dedicated OpenAI Images configuration.
- **Search when you need it.** Connect a web-search service or use model-native search where available.
- **Keep your place.** Search conversation history, pin important chats, and organize work by project.
- **Longer-running conversations.** Context usage indicators and automatic context compaction help manage
  model limits while preserving the original stored messages.
- **Your data, manageable.** Local chat storage and backup/restore controls;
  optional iCloud sync only in builds signed with the required CloudKit entitlements.

Features such as vision, reasoning, search, attachments, and tools depend on the provider and model.
Configuration overrides cannot add capabilities that an endpoint does not support.
See the [configuration guide](docs/guide.md) for model controls, custom headers, and image-generation limits.

## From chat to project work

### Workspaces

Create a workspace from the chevron beside **New Chat** and choose a local project folder.
Chats in that workspace share the folder as their file-tool root and execution working directory.
Open the file panel to browse it, preview files, or drag a file into the message input as a reference.
Type **`@`** to find a file or directory without leaving the conversation.

A root **`AGENTS.md`** can provide project instructions alongside your selected assistant's prompt.
Its contents are sent to the model; keep secrets out of it.
**Temporary Chats** uses a shared temporary folder instead of a project folder; it is not a private or
automatically erased conversation mode.

<p align="center">
  <img width="1152" alt="Chatmice workspace with demonstration project files and tool activity" src="docs/images/chatmice-workspace.webp" />
</p>

### Assistants and tools

| Capability | What you can do today |
| --- | --- |
| **Personas / roles** | Save task-specific system prompts in **Settings → AI Assistants** and switch assistants from the conversation title. |
| **Skills** | Install reusable `SKILL.md` instruction bundles in **Settings → Skills**. The assistant can read selected skills when relevant. |
| **MCP** | Connect local stdio or remote HTTP/SSE servers in **Settings → MCP Servers**, including OAuth-enabled services. |
| **File tools** | Read, write, and edit workspace text files, list directories, and query local SQLite databases read-only. |
| **Code execution** | Run Bash commands and Python 3 for calculations and command-line work, with configurable execution approval. Python 3 must be installed locally. |
| **Basic computer use** | Opt in to main-display screenshots, coordinate-based mouse clicks, text entry, and a small set of keyboard keys. Requires macOS permissions. |

Use **Settings → Tools** to enable capabilities and set the **Default Tool List**.
Each conversation's **Tools** menu can narrow its selection, including individual skills and MCP servers.
Only enable tools and third-party skills you trust, and use a model that supports tool calling.

<p align="center">
  <img width="960" alt="Chatmice tool settings and system permission controls" src="docs/images/chatmice-capabilities.webp" />
</p>

### Understand the boundaries

Workspace file tools reject paths outside the selected folder. Bash and Python run under subprocess
sandbox profiles: workspace writes are allowed, and system/toolchain locations remain readable.
**Bash has network access; Python's sandbox denies it.** These restrictions are not a virtual machine
or complete host isolation, and the Chatmice app itself does not run inside Apple's App Sandbox.

Computer use operates on the real desktop, not inside the workspace sandbox. Its current keyboard tool
supports Return, Tab, Space, Delete, Escape, and arrow keys—not a full desktop automation system.
Local MCP servers run as separate processes and are **not** covered by the Bash/Python sandbox profiles;
remote servers have their own permissions and policies. Approval settings may allow actions without
another prompt. Review them before letting an assistant change files or operate apps.

## Privacy and permissions

- **On your Mac:** chats and app data are stored locally; API keys, custom provider header values,
  and MCP OAuth credentials use Apple Keychain. Local storage does not make model requests local.
- **With a provider or tool:** prompts, included attachments, workspace instructions, and relevant tool
  results are sent to the configured model provider. MCP calls send arguments to the chosen server.
  Their retention, billing, and privacy policies apply. Screenshots may include anything on the main display.
- **With macOS:** Screen Recording is required for screenshots and Accessibility for mouse/keyboard control.
  These are system permissions, separate from workspace access and tool selection.
- **With iCloud:** eligible builds can optionally sync chats and configuration through Apple's services,
  with API-key syncing through iCloud Keychain. Availability depends on the installed build and signing.

## Future direction

Chatmice is actively developed. Directions under consideration include:

- **Stronger, extended sandboxing:** more comprehensive isolation and finer control over tool access.
- **Computer-use agent (CUA) integration:** a more capable workflow beyond today's basic screen/input tools.

These are future directions, **not available features or promises of a release date**.

## Build and contribute

For a local development build, use **Xcode 26 or later** with the macOS SDK and allow Xcode to resolve
Swift package dependencies. The deployment target remains macOS 15.

```bash
git clone https://github.com/xeric/Chatmice.git
cd Chatmice
open Chatmice.xcodeproj
```

Select the **Chatmice** scheme and **My Mac**, choose **Debug**, and configure signing for your Mac.
Debug uses the no-iCloud entitlements. See [local builds and iCloud](docs/guide.md#local-builds-and-icloud)
for command-line builds, local signing, and custom CloudKit setup.

Bug reports and pull requests are welcome. Check [existing issues](https://github.com/xeric/Chatmice/issues)
first; include your macOS/app version and reproduction steps, and redact keys, private endpoints,
personal conversations, and other sensitive data.

## License and acknowledgments

Chatmice is licensed under [Apache-2.0](LICENSE.md) and is derived from
[macai](https://github.com/Renset/macai), created by **Renat Notfullin and contributors**.
Original copyright and attribution notices are retained as Chatmice develops its own product direction.
See [Credits](Credits.rtf) for third-party acknowledgments.
