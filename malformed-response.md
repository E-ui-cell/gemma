# Handling `MALFORMED_RESPONSE` & Thinking Token Exhaustion in Reasoning Models

## 1. Root Cause Analysis (`MALFORMED_RESPONSE`)
When working with Large Reasoning Models (LRMs) like Gemini thinking models or OpenAI o-series, models generate an internal, hidden or structured chain-of-thought (CoT) before outputting a final answer. 

`MALFORMED_RESPONSE` (or thought-only cutoffs) occurs when:
- **Thinking Token Exhaustion:** The model's internal reasoning loop consumes the entire `max_output_tokens` or thinking budget before writing out a final response text or tool call.
- **Interrupted Generation:** Stream connections or token limits cut off the generation mid-thought, resulting in missing completion markers or invalid block payloads.

---

## 2. Industry Best Practices & Standards
1. **Preserve Cryptographic Signatures:** Never tamper with or strip provider-managed reasoning blocks (`thoughtSignature`). Dropping them breaks the model's stateful continuity across multi-turn API calls.
2. **Budget Guardrails:** Explicitly configure thinking budgets (`thinkingBudget` / `thinkingLevel`) to reserve sufficient headroom for final answer generation.
3. **Graceful Self-Healing (Auto-Resume):** Rather than throwing a fatal terminal error that halts the agent, production coding agents should catch thought-only cutoffs and automatically trigger a **self-healing resume** loop.

---

## 3. Proposed Self-Healing & Resume Architecture
To achieve safe operational continuity without user intervention:
1. **Intercept Finish Reason:** Monitor stream completion for `finishReason = MALFORMED_RESPONSE` or empty text with active thoughts.
2. **Retain Partial Reasoning Context:** Keep the partial reasoning structure intact without poisoning `$Contents` with corrupted text.
3. **Automated Continuation Prompt:** Inject a silent recovery message (*"Continue seamlessly from your previous reasoning and output the final answer or code"*), allowing the model to pick up where it left off.
