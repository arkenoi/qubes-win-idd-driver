# One-shot check for the ps-embedded branch (GitHub issue 5) - run once on a Windows guest, then this folder is deleted.
# For every applied site: PowerShell's OWN parser reads the OLD script, the here-string that starts on the recorded line
# gives its value from the AST, and that must equal - case- and byte-exact - the sibling file read back the way the new
# line reads it (Get-Content -Raw, TrimEnd CR/LF) with each token put back as its original source text. Done on the
# bundle as shipped (LF) and on CRLF copies of both, as the release payload is checked out.
param([string]$Bundle = $PSScriptRoot, [string]$Manifest = (Join-Path $PSScriptRoot 'manifest.json'))
$ErrorActionPreference = 'Stop'
$sites = Get-Content -LiteralPath $Manifest -Raw | ConvertFrom-Json
$bad = 0; $n = 0
foreach ($eol in @("`n", "`r`n")) {
    $tag = if ($eol -eq "`n") { 'LF' } else { 'CRLF' }
    foreach ($s in $sites) {
        $old = Join-Path $Bundle $s.old; $sib = Join-Path $Bundle $s.sib
        $oldT = Join-Path $env:TEMP ('pev-old-' + [IO.Path]::GetFileName($s.old))
        $sibT = Join-Path $env:TEMP ('pev-sib-' + [IO.Path]::GetFileName($s.sib))
        [IO.File]::WriteAllText($oldT, ([IO.File]::ReadAllText($old) -replace "`r?`n", $eol))
        [IO.File]::WriteAllText($sibT, ([IO.File]::ReadAllText($sib) -replace "`r?`n", $eol))
        $tok = $null; $err = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($oldT, [ref]$tok, [ref]$err)
        $hs = @($ast.FindAll({ param($a)
            ($a -is [System.Management.Automation.Language.StringConstantExpressionAst] -or
             $a -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) -and
            "$($a.StringConstantType)" -like '*HereString' -and $a.Extent.StartLineNumber -eq [int]$s.line }, $true))
        $n++
        if ($hs.Count -ne 1) { $bad++; "FAIL $tag $($s.site): $($hs.Count) here-strings start on line $($s.line)"; continue }
        $want = $hs[0].Value
        $got = (Get-Content -LiteralPath $sibT -Raw).TrimEnd("`r", "`n")
        foreach ($t in @($s.tokens)) { $got = $got.Replace($t.token, $t.source) }
        if ($got -cne $want) {
            $bad++; $i = 0; while ($i -lt [Math]::Min($got.Length, $want.Length) -and $got[$i] -ceq $want[$i]) { $i++ }
            "FAIL $tag $($s.site): differs at char $i (want $($want.Length) chars, got $($got.Length))"
        } else { "PASS $tag $($s.site) ($($want.Length) chars)" }
        Remove-Item -LiteralPath $oldT, $sibT -Force
    }
}
"RESULT checked=$n failed=$bad"
if ($bad) { exit 1 }
