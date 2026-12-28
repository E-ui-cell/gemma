# ==============================================================================
# PLAN-CONSULT-EXECUTE MULTI-AGENT WORKFLOW (Antigravity-Compatible)
# ==============================================================================

function Invoke-GemmaTeamTurn {
    $script:AutoApproveCurrentTurn = $false
    param(
        [string]$UserPrompt,
        [object]$History
    )

    $savedModel = $script:MODEL

    try {
        Write-Host "`n[Team] Phase 1/3: Analyzing and planning..." -ForegroundColor Cyan
        $planPrompt = "[ARCHITECT MODE - STEP 1]: Analyze the user's request and create a concrete technical implementation plan. Keep Windows PowerShell 5.1 constraints in mind (no ternary '?', no null-coalescing '??', TLS 1.2, STA safety).`n`nUser Request: $UserPrompt"
        $planTurn = @{ role = "user"; parts = @(@{ text = $planPrompt }) }
        [void]$History.Add($planTurn)
        
        . (Join-Path $PSScriptRoot 'Turn.ps1')
        
        $lastModelTurn = $History | Where-Object { $_.role -eq "model" } | Select-Object -Last 1
        $initialPlan = if ($lastModelTurn) {
            (@($lastModelTurn.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }) -join "`n")
        } else {
            "Proceed with execution ensuring PowerShell 5.1 compatibility."
        }
        Write-Host "[Team] Initial plan generated." -ForegroundColor DarkCyan

        Write-Host "`n[Team] Phase 2/3: Consulting and reviewing plan..." -ForegroundColor Yellow
        $consultPrompt = "[CONSULTANT MODE - STEP 2]: Review the proposed execution plan below. Identify any missing edge cases, potential bugs, or PowerShell 5.1 compatibility violations. Provide concise, actionable suggestions and corrections.`n`nProposed Plan:`n$initialPlan"
        $consultTurn = @{ role = "user"; parts = @(@{ text = $consultPrompt }) }
        [void]$History.Add($consultTurn)
        
        . (Join-Path $PSScriptRoot 'Turn.ps1')
        
        $consultModelTurn = $History | Where-Object { $_.role -eq "model" } | Select-Object -Last 1
        $consultFeedback = if ($consultModelTurn) {
            (@($consultModelTurn.parts | Where-Object { $_.text -and -not $_.thought } | ForEach-Object { [string]$_.text }) -join "`n")
        } else {
            "No specific objections. Proceed."
        }
        Write-Host "[Team] Consultant feedback received." -ForegroundColor DarkYellow

        Write-Host "`n[Team] Phase 3/3: Executing with consultant suggestions..." -ForegroundColor Green
        $executionPrompt = "[CODER & EXECUTION MODE - STEP 3]:`nOriginal User Request:`n$UserPrompt`n`nInitial Plan:`n$initialPlan`n`nConsultant Feedback & Suggestions (incorporate these):`n$consultFeedback`n`nNow execute the task using your tools."
        $execTurn = @{ role = "user"; parts = @(@{ text = $executionPrompt }) }
        [void]$History.Add($execTurn)
        
        . (Join-Path $PSScriptRoot 'Turn.ps1')
        Write-Host "[Team] Execution complete." -ForegroundColor Green

    } finally {
        $script:MODEL = $savedModel
    }
}
