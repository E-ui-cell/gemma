# Pictures & Files Offloading To Nothingness (No Disk Writes) - Implementation Plan

## 1. Objective
Ensure that all transient images and files attached via `.shot`, `.paste`, or clipboard inputs are **never** persisted to disk (no local image files written) and are purged/stubbed out of session history (`$Contents`) during offloading and session exports (`.exportsession` / `.save`), effectively offloading them to nothingness to eliminate token bloat and disk persistence.

---

## 2. Core Principles
1. **Zero Disk Persistence:** Transient screenshots and pasted clipboard images must stay purely in memory during processing and must never create temporary files on disk.
2. **Purge on Offload ("Nothingness"):** Once a turn completes or when session serialization occurs, raw base64 `inline_data` blobs are replaced with lightweight text stubs (e.g. `[Attached image offloaded to nothingness]`) rather than written to session JSON files.
3. **Clean Session Exports:** `.exportsession` and `.save` must automatically sanitize historical `inline_data` parts so exported session files remain ultra-lean and free of bulky base64 payloads.

---

## 3. Implementation Steps (`agent\Conversation.ps1` & `agent\ChatLoop.ps1`)

### Step 1: Enforce Memory-Only Handling
- Ensure image capture (`.shot`) and clipboard image ingestion (`.paste`) pass byte arrays directly into active turn memory without dropping temporary `.png` files onto the file system.

### Step 2: Update Session Export Sanitization (`agent\ChatLoop.ps1`)
- Modify `.exportsession` and checkpoint saving routines to iterate through `$Contents`, identifying any `inline_data` or `inlineData` parts, and replacing their raw base64 data with a clean stub:
  ```powershell
  @{ text = "[Attached image offloaded to nothingness]" }
  ```
- This guarantees `.json` session files exported to disk never contain multi-megabyte base64 image strings.

### Step 3: Extend Runtime Offloading (`Remove-GemmaConsumedImages`)
- Ensure all consumed or historical image parts are permanently stripped from `$Contents` after assistant response generation, freeing up RAM and preventing any subsequent serialization leak.

---
## also tab completions missing for commands `.paste` and `.copy`
---
## 4. Verification & Testing
1. Take a screenshot with `.shot` or paste an image with `.paste`.
2. Run an export session: `.exportsession test-clean`
3. Inspect `test-clean.json` to verify that `inline_data` base64 blobs are completely absent and replaced by the offloaded text stub.


