# GEMMA Agent Persistent Memory (`memory.md`)

## 1. Environment & Architecture
- **Location:** `C:\Users\Jeroen\Desktop\gemma-grok`
- **Shell:** Windows PowerShell 5.1 / PowerShell 7 (UTF-8 console alignment).
- **Core Modules:**
  - `gemma.ps1`: Primary entry point & initialization loop.
  - `agent\` (`ChatLoop.ps1`, `Conversation.ps1`, `Turn.ps1`, `Tools.ps1`, `Settings.ps1`, `Skills.ps1`): Agent state, turn orchestration, tool invocation, and history bounding.
  - `providers\` (`Antigravity.ps1`, `OpenAI.ps1`, `Groq.ps1`): API integrations, OAuth, and search fallback engines.
  - `ui\` (`LineEditor.ps1`, `Output.ps1`, `Tui.ps1`, `ModelPicker.ps1`): Rich terminal UI, multiline line editor, Ctrl+V clipboard paste, syntax & color formatting.
  - `windows\` (`Native.ps1`): Native Win32 API and UI Automation hooks.

---

## 2. Web Search Fallback Hierarchy
1. **Primary:** Google Search grounding (Antigravity OAuth).
2. **First Fallback:** Tavily AI Search API (designed in `tavily.md`, invoked when Google Grounding fails or is OFF).
3. **Second / Final Fallback:** Bing HTML scraper (`Invoke-GemmaFallbackWebSearch`) if Tavily fails or is unconfigured.

---

## 3. Image Offloading & Nothingness (`pictures-files-offloading.md`)
- **Runtime Offloading:** `Remove-GemmaConsumedImages` stubs out historical base64 images from earlier turns during API requests to prevent token burn.
- **Session Export Sanitization:** Inline base64 images (`inline_data`) in session exports (`.exportsession`) are offloaded to nothingness (replaced with text stubs) to prevent disk session files (`latest.json`, `search.json`) from bloating with multi-megabyte payloads.

---

## 4. Key Interactive Commands
- `.q` : Quit agent
- `.clear` : Clear screen / history
- `.save` / `.exportsession` : Export conversation session (with image offloading stubs)
- `.loadsession <name>` : Load saved session
- `.grounding [on|off|status]` : Toggle Google search grounding
- `.paste [prompt]` : Paste file, image, or text from clipboard
- `.shot` : Take screenshot and attach to turn
- `.model <provider:model>` : Switch active provider/model
- `.verbose` : Toggle thought summary visibility
- `-p <request>` / `-e <command>` : Direct prompt / command execution
