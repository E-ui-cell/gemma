# Tavily Search API Integration Plan for GEMMA

## 1. Overview
This document outlines the architectural plan and technical specifications for integrating **Tavily AI Search API** into GEMMA as the primary fallback and high-precision search provider when Google Search grounding is disabled or unauthenticated. Replacing the Bing HTML scraping fallback with Tavily eliminates CAPTCHAs, ad redirects, and unreliable parsing.

---

## 2. Tavily API Specifications
- **Endpoint:** `https://api.tavily.com/search`
- **Method:** `POST`
- **Content-Type:** `application/json`
- **Request Payload:**
  ```json
  {
    "api_key": "tvly-...",
    "query": "<search query>",
    "search_depth": "advanced",
    "max_results": 5,
    "include_answer": true
  }
  ```
- **Response Structure:**
  - `answer`: AI-synthesized markdown summary answering the query.
  - `results`: Array of objects containing:
    - `title`: Page title
    - `url`: Direct source URL
    - `content`: Extracted relevant text chunk / snippet
    - `score`: Relevance confidence score

---

## 3. Configuration & Key Management (`config\Defaults.ps1`)
Add Tavily API key rotation support to centralize runtime settings:
```powershell
$script:TavilyApiKeys = @(
    $env:TAVILY_API_KEY
    $env:TAVILY_APIJ
) | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } |
    ForEach-Object { ([string]$_).Trim() }
$script:MiraTavilyApiKeyIndex = 0
```

---

## 4. Search Execution & Fallback Logic (`providers\Antigravity.ps1`)
Update `Invoke-GemmaFallbackWebSearch` to query Tavily first. If Tavily succeeds, return structured AI answers and sources. If Tavily is unconfigured or returns an error, seamlessly fall back to the legacy Bing HTML scraper.

```powershell
function Invoke-GemmaFallbackWebSearch {
    param([string]$Query)
    if ([string]::IsNullOrWhiteSpace($Query)) { throw 'web_search requires a non-empty query.' }

    # 1. Try Tavily AI Search API if configured
    if ($null -ne $script:TavilyApiKeys -and $script:TavilyApiKeys.Count -gt 0) {
        $tavilyKey = $script:TavilyApiKeys[$script:MiraTavilyApiKeyIndex % $script:TavilyApiKeys.Count]
        if (-not [string]::IsNullOrWhiteSpace($tavilyKey)) {
            try {
                $tavilyBody = @{
                    api_key = $tavilyKey.Trim()
                    query = $Query
                    search_depth = 'advanced'
                    max_results = 5
                    include_answer = $true
                } | ConvertTo-Json -Depth 10

                $tavilyResp = Invoke-RestMethod -Uri 'https://api.tavily.com/search' -Method Post -ContentType 'application/json' -Body $tavilyBody -TimeoutSec 30
                $lines = New-Object System.Collections.Generic.List[string]
                $sourcesList = New-Object System.Collections.Generic.List[string]

                if ($null -ne $tavilyResp.answer) {
                    [void]$lines.Add("Tavily AI Summary: $($tavilyResp.answer)")
                }
                if ($null -ne $tavilyResp.results) {
                    foreach ($r in $tavilyResp.results) {
                        $title = [string]$r.title
                        $url = [string]$r.url
                        $content = [string]$r.content
                        if ($title -and $url) {
                            [void]$lines.Add("- $title`n  $url`n  $content")
                            [void]$sourcesList.Add($url)
                        }
                    }
                }
                if ($lines.Count -gt 0) {
                    $research = "Web search results from Tavily AI Search API:`n" + [string]::Join("`n`n", $lines)
                    if ($research.Length -gt $MIRA_MAX_SEARCH_OUTPUT_CHARS) { $research = $research.Substring(0, $MIRA_MAX_SEARCH_OUTPUT_CHARS) + "`n[Search results truncated]" }
                    return @{ query = $Query; research = $research; sources = $sourcesList.ToArray(); search_queries = @($Query); search_model = 'tavily' }
                }
            } catch {
                # Tavily failed; fall through to Bing scrape fallback
            }
        }
    }

    # 2. Fallback to Bing scraper (legacy safeguard)
    ...
}
```

---

## 5. Verification & Testing
1. Set environment variable: `$env:TAVILY_API_KEY = "tvly-..."`
2. Disable Google Grounding in GEMMA: `.grounding off`
3. Execute a search prompt: `-p latest news about space exploration`
4. Confirm `search_model` returns `'tavily'` and produces clean AI summaries and direct source URLs.
