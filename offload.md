# AI Coding Agent Tool Output Offloading & Context Management Report

- **Date:** 2026-12-26
- **Repo:** `gemma-opencode`
- **Scope:** Analysis of how modern coding agents (Cline, OpenCode, Codex, Pi) and Gemma handle long tool outputs, file offloading, and token management.

---

## 1. Industry Benchmark Approaches

### **Cline / Claude Dev**
- **Threshold-based Truncation:** Imposes a strict character limit (`TOOL_RESULT_CHAR_LIMIT`).
- **Sliding Verbatim Window:** Keeps only the newest tool outputs (typically the last 3 to 6 results) fully verbatim.
- **Older Result Truncation:** Automatically truncates older tool outputs, leaving a concise head snippet and an explanatory note (`[... older tool output truncated ...]`) to prevent exponential token growth.

### **OpenCode & Terminal Coding Agents**
- **In-Place Truncation:** Preserves metadata (command name, status, file path) while slicing bulky strings (grep results, file contents, stdout) down to a manageable budget (e.g., first 2,000 characters).
- **Reference Over Dump:** Encourages working with line ranges and targeted searches rather than dumping entire files into prompts.

### **Pi & REPL Agents**
- **Streaming Summarization:** Pipes bulky logs through line counters, keeping exit codes and the last few lines of stderr/stdout while discarding verbose intermediate noise.

---

## 2. Gemma's Two Offloading Strategies

1. **In-Memory Store with Recall (`TO` IDs):**
   - Huge tool outputs are stored in a local session hashtable.
   - The history carries a compact stub (e.g., `[tool output offloaded id=TO1; ... chars]`).
   - The model can pull the full text back on demand using the `recall_tool_output` tool.

2. **In-Place History Shriniking:**
   - Older tool outputs in conversation history are actively truncated (keeping a head snippet) and marked with `_truncated = true` to keep subsequent request payloads lean without needing separate recall calls.

---

## 3. Key Takeaways for Token Economy
- **Sweet Spot Threshold:** Setting offload thresholds too low (e.g., 100 chars) causes excessive back-and-forth recall calls. Setting them around **4,000 characters** (default) or truncating older history keeps chat payloads optimal and responsive.