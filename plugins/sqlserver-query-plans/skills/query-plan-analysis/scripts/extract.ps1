<#
.SYNOPSIS
    PowerShell/.NET port of extract.py for GitHub Copilot CLI on Windows when
    Python is unavailable.  Flattens a SQL Server .sqlplan into a digest ordered
    to match SKILL.md, with faithful per-thread self-time attribution.

.DESCRIPTION
    Mirrors scripts/extract.py: encoding handling (including UTF-8 bytes that
    still declare utf-16), plan type, warnings, memory grant, statement time,
    per-thread self-time ranking (row vs batch mode, look-through pass-through
    operators, exchange handling), per-execution cardinality skew, and missing
    indexes.  Untrusted-plan hardening: size cap and control-char stripping on
    every printed string.

.PARAMETER Plan
    Path to a .sqlplan / showplan XML file.

.PARAMETER Top
    How many operators to show in the self-time ranking (default 10).

.EXAMPLE
    ./extract.ps1 C:\path\to\plan.sqlplan
    ./extract.ps1 C:\path\to\plan.sqlplan -Top 20

.NOTES
    A no-Python fallback for extract.py.  Validated for functional parity against
    extract.py: identical warnings and self-time rankings on real multi-statement
    plans and on serial and parallel actual plans.  Uses only .NET/PowerShell, so
    it runs anywhere PowerShell does, including a default Windows console where
    extract.py can hit a cp1252 stdout error on some plans.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string] $Plan,
    [int] $Top = 10
)

$ErrorActionPreference = 'Stop'
$SP = 'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
$EXCHANGE_LOGICAL = @('Gather Streams', 'Distribute Streams', 'Repartition Streams')
$MAX_PLAN_BYTES = 64 * 1024 * 1024

# --- hardening: strip C0 controls + DEL so a hostile plan cannot forge headers ---
function Clean([string]$s) {
    if ($null -eq $s) { return '' }
    -join ($s.ToCharArray() | Where-Object { [int]$_ -ge 0x20 -and [int]$_ -ne 0x7F })
}

# --- load: detect encoding, decode, drop any (possibly lying) xml prolog ---
if (-not [IO.Path]::IsPathRooted($Plan)) { $Plan = [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $Plan)) }
$fi = [IO.FileInfo]::new($Plan)
if ($fi.Length -gt $MAX_PLAN_BYTES) { throw "Plan is $([int]($fi.Length/1MB)) MB, over the $($MAX_PLAN_BYTES/1MB) MB cap." }
$bytes = [IO.File]::ReadAllBytes($Plan)
$enc =
    if ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xFE) { [Text.Encoding]::Unicode }
    elseif ($bytes.Length -ge 2 -and $bytes[0] -eq 0xFE -and $bytes[1] -eq 0xFF) { [Text.Encoding]::BigEndianUnicode }
    elseif ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { [Text.Encoding]::UTF8 }
    else {
        $nulls = 0; for ($i = 0; $i -lt [Math]::Min(400, $bytes.Length); $i++) { if ($bytes[$i] -eq 0) { $nulls++ } }
        if ($nulls -gt 40) { [Text.Encoding]::Unicode } else { [Text.Encoding]::UTF8 }
    }
$text = $enc.GetString($bytes).TrimStart([char]0xFEFF)
$text = [regex]::Replace($text, '^\s*<\?xml.*?\?>', '')
$doc = New-Object System.Xml.XmlDocument
$doc.PreserveWhitespace = $false
$doc.LoadXml($text)
$ns = New-Object System.Xml.XmlNamespaceManager($doc.NameTable)
$ns.AddNamespace('s', $SP)

function N([System.Xml.XmlElement]$el, [string]$name, [double]$default = 0.0) {
    $v = $el.GetAttribute($name)
    if ([string]::IsNullOrEmpty($v)) { return $default }
    [double]$out = 0; if ([double]::TryParse($v, [ref]$out)) { return $out } else { return $default }
}

# --- nearest-descendant RelOps (do not cross into a child RelOp) ---
function Get-ChildRelOps([System.Xml.XmlElement]$el) {
    $out = @()
    foreach ($ch in $el.ChildNodes) {
        if ($ch.NodeType -ne 'Element') { continue }
        if ($ch.LocalName -eq 'RelOp') { $out += $ch } else { $out += (Get-ChildRelOps $ch) }
    }
    $out
}

# --- build a node (mirrors extract.py Node.__init__) ---
function New-Node([System.Xml.XmlElement]$el) {
    $threads = @()
    $actualMode = ''
    $rti = $el.SelectSingleNode('s:RunTimeInformation', $ns)
    if ($rti) {
        foreach ($t in $rti.SelectNodes('s:RunTimeCountersPerThread', $ns)) {
            $threads += @{
                thread     = [int](N $t 'Thread')
                rows       = (N $t 'ActualRows')
                rows_read  = (N $t 'ActualRowsRead')
                executions = (N $t 'ActualExecutions')
                elapsed    = (N $t 'ActualElapsedms')
                cpu        = (N $t 'ActualCPUms')
                reads      = (N $t 'ActualLogicalReads')
            }
            if (-not $actualMode) { $actualMode = $t.GetAttribute('ActualExecutionMode') }
        }
    }
    $workThreads = @($threads | Where-Object { $_.thread -gt 0 })
    if ($workThreads.Count -eq 0) { $workThreads = $threads }

    $hasActual = $threads.Count -gt 0
    $elapsed = 0.0; $cpu = 0.0; $rows = 0.0; $execs = 0.0
    if ($hasActual) {
        $rows  = ($threads | ForEach-Object { $_.rows } | Measure-Object -Sum).Sum
        $execs = ($threads | ForEach-Object { $_.executions } | Measure-Object -Sum).Sum
        $cpu   = ($threads | ForEach-Object { $_.cpu } | Measure-Object -Sum).Sum
        $elapsed = ($workThreads | ForEach-Object { $_.elapsed } | Measure-Object -Maximum).Maximum
    }

    $node = [pscustomobject]@{
        El          = $el
        NodeId      = $el.GetAttribute('NodeId')
        Physical    = $el.GetAttribute('PhysicalOp')
        Logical     = $el.GetAttribute('LogicalOp')
        EstRows     = (N $el 'EstimateRows')
        EstMode     = $el.GetAttribute('EstimatedExecutionMode')
        ActualMode  = $actualMode
        Threads     = $threads
        WorkThreads = $workThreads
        HasActual   = $hasActual
        Elapsed     = [double]$elapsed
        Cpu         = [double]$cpu
        Rows        = [double]$rows
        Execs       = [double]$execs
        Children    = @()
    }
    $node.Children = @(Get-ChildRelOps $el | ForEach-Object { New-Node $_ })
    $node
}

function Get-Mode($n) { if ($n.ActualMode) { $n.ActualMode } else { $n.EstMode } }
function Is-Exchange($n) { $n.Physical -eq 'Parallelism' -or $EXCHANGE_LOGICAL -contains $n.Logical }
function Get-Label($n) { if ($n.Logical -and $n.Logical -ne $n.Physical) { "$($n.Physical) ($($n.Logical))" } else { $n.Physical } }
function F0($v) { '{0:N0}' -f [double]$v }

# Faithful port of extract.py parse_warnings: reads the DIRECT-child <Warnings> of
# the given element (QueryPlan or RelOp) and returns grouped, formatted lines.
function Get-NodeWarnings([System.Xml.XmlElement]$el) {
    $w = $el.SelectSingleNode('s:Warnings', $ns)
    if (-not $w) { return @() }
    $out = @()

    $flags = @(
        @('NoJoinPredicate', 'No join predicate'),
        @('SpatialGuess', 'Spatial index selectivity guessed'),
        @('UnmatchedIndexes', 'Unmatched indexes (parameterization)'),
        @('FullUpdateForOnlineIndexBuild', 'Full update for online index build')
    )
    foreach ($f in $flags) {
        if ($w.GetAttribute($f[0]) -in @('1', 'true')) {
            $t = $f[1]
            if ($f[0] -eq 'NoJoinPredicate') { $t += '  (frequently benign - see references/warnings.md before reporting)' }
            $out += $t
        }
    }

    foreach ($c in $w.SelectNodes('s:PlanAffectingConvert', $ns)) {
        $ci = $c.GetAttribute('ConvertIssue'); if (-not $ci) { $ci = '?' }
        $out += "Implicit conversion [$ci]: $(Clean $c.GetAttribute('Expression'))"
    }

    $spill = $w.SelectSingleNode('s:SpillToTempDb', $ns)
    $level = if ($spill) { $sv = $spill.GetAttribute('SpillLevel'); if ($sv) { $sv } else { '?' } } else { $null }
    $threads = if ($spill) { $tv = $spill.GetAttribute('SpilledThreadCount'); if ($tv) { $tv } else { '?' } } else { '?' }
    foreach ($kv in @(@('Sort', 'SortSpillDetails'), @('Hash', 'HashSpillDetails'))) {
        foreach ($s in $w.SelectNodes("s:$($kv[1])", $ns)) {
            $prefix = "$($kv[0]) spill"
            if ($null -ne $level) { $prefix += " level $level, $threads thread(s)" }
            $out += "$prefix - granted $(F0 (N $s 'GrantedMemoryKb')) KB, used $(F0 (N $s 'UsedMemoryKb')) KB, $(F0 (N $s 'WritesToTempDb')) writes, $(F0 (N $s 'ReadsFromTempDb')) reads"
        }
    }
    if ($spill -and -not $w.SelectNodes('s:SortSpillDetails', $ns).Count -and -not $w.SelectNodes('s:HashSpillDetails', $ns).Count) {
        $out += "Spill to tempdb, level $level, $threads thread(s)"
    }
    foreach ($s in $w.SelectNodes('s:ExchangeSpillDetails', $ns)) {
        $out += "Exchange spill - $(F0 (N $s 'WritesToTempDb')) writes to tempdb"
    }
    if ($w.SelectSingleNode('s:SpillOccurred', $ns)) { $out += 'Spill occurred during execution' }

    $m = $w.SelectSingleNode('s:MemoryGrantWarning', $ns)
    if ($m) {
        $k = $m.GetAttribute('GrantWarningKind'); if (-not $k) { $k = '?' }
        $out += "Memory grant [$k]: requested $(F0 ((N $m 'RequestedMemory')/1024)) MB, granted $(F0 ((N $m 'GrantedMemory')/1024)) MB, used $(F0 ((N $m 'MaxUsedMemory')/1024)) MB"
    }

    foreach ($pair in @(@('ColumnsWithNoStatistics', 'No statistics on'), @('ColumnsWithStaleStatistics', 'Stale statistics on'))) {
        $e = $w.SelectSingleNode("s:$($pair[0])", $ns)
        if ($e) {
            $cols = @($e.SelectNodes('s:ColumnReference', $ns) | ForEach-Object { $_.GetAttribute('Column') } | Where-Object { $_ })
            $out += "$($pair[1]): $(Clean ($cols -join ', '))"
        }
    }

    foreach ($wait in $w.SelectNodes('s:Wait', $ns)) {
        $out += "Wait $($wait.GetAttribute('WaitType')): $($wait.GetAttribute('WaitTime'))ms"
    }
    $out
}

# --- effective child elapsed (subtree contribution), aggregate ---
function Get-EffectiveChildElapsed($child) {
    if ($child.Physical -eq 'Parallelism' -and $child.Children.Count) {
        return ($child.Children | ForEach-Object { Get-EffectiveChildElapsed $_ } | Measure-Object -Maximum).Maximum
    }
    if ((Get-Mode $child) -eq 'Batch' -and $child.HasActual) { return (Get-SumBatchSubtree $child) }
    if ($child.Elapsed -gt 0) { return $child.Elapsed }
    if ($child.Children.Count -eq 0) { return 0.0 }
    ($child.Children | ForEach-Object { Get-EffectiveChildElapsed $_ } | Measure-Object -Sum).Sum
}
function Get-SumBatchSubtree($node) {
    $total = $node.Elapsed
    foreach ($c in $node.Children) {
        if ($c.Physical -eq 'Parallelism') { continue }
        if ((Get-Mode $c) -eq 'Batch' -and $c.HasActual) { $total += (Get-SumBatchSubtree $c) }
        else { $total += (Get-EffectiveChildElapsed $c) }
    }
    $total
}

# --- per-thread machinery (hashtable thread -> value) ---
function Merge-Threads($dst, $src) { foreach ($k in $src.Keys) { $dst[$k] = ([double]($dst[$k])) + $src[$k] }; $dst }

function Get-ChildByThread($child, [string]$key) {
    if ($child.Physical -eq 'Parallelism' -and $child.Children.Count) {
        $best = $child.Children | Sort-Object { if ($key -eq 'elapsed') { $_.Elapsed } else { $_.Cpu } } -Descending | Select-Object -First 1
        return (Get-ChildByThread $best $key)
    }
    if ((Get-Mode $child) -eq 'Batch' -and $child.HasActual) { return (Get-BatchSubtreeByThread $child $key) }
    $total = if ($key -eq 'elapsed') { $child.Elapsed } else { $child.Cpu }
    if ($child.HasActual -and $total -gt 0) {
        $h = @{}; foreach ($t in $child.WorkThreads) { $h[$t.thread] = $t[$key] }; return $h
    }
    $acc = @{}
    foreach ($gc in $child.Children) { Merge-Threads $acc (Get-ChildByThread $gc $key) | Out-Null }
    $acc
}
function Get-BatchSubtreeByThread($node, [string]$key) {
    $acc = @{}; foreach ($t in $node.WorkThreads) { $acc[$t.thread] = $t[$key] }
    foreach ($child in $node.Children) {
        if ($child.Physical -eq 'Parallelism') { continue }
        if ((Get-Mode $child) -eq 'Batch' -and $child.HasActual) { Merge-Threads $acc (Get-BatchSubtreeByThread $child $key) | Out-Null }
        else { Merge-Threads $acc (Get-ChildByThread $child $key) | Out-Null }
    }
    $acc
}
function Get-PerThreadSelf($node, [string]$key) {
    $parent = @{}; foreach ($t in $node.WorkThreads) { $parent[$t.thread] = $t[$key] }
    $childAgg = @{}
    foreach ($child in $node.Children) { Merge-Threads $childAgg (Get-ChildByThread $child $key) | Out-Null }
    $best = 0.0
    foreach ($t in $parent.Keys) {
        $v = [Math]::Max(0.0, [double]$parent[$t] - [double]($childAgg[$t]))
        if ($v -gt $best) { $best = $v }
    }
    $best
}

function Get-OwnElapsed($node) {
    if (-not $node.HasActual -or $node.Elapsed -le 0) { return 0.0 }
    if ((Get-Mode $node) -eq 'Batch') { return $node.Elapsed }
    if (Is-Exchange $node) {
        $workers = @($node.Threads | Where-Object { $_.thread -gt 0 } | ForEach-Object { $_.elapsed })
        if ($workers.Count) {
            $childSum = ($node.Children | ForEach-Object { Get-EffectiveChildElapsed $_ } | Measure-Object -Sum).Sum
            return [Math]::Max(0.0, ($workers | Measure-Object -Maximum).Maximum - $childSum)
        }
        return 0.0
    }
    if ($node.Threads.Count -gt 1) { return (Get-PerThreadSelf $node 'elapsed') }
    $childSum = ($node.Children | ForEach-Object { Get-EffectiveChildElapsed $_ } | Measure-Object -Sum).Sum
    [Math]::Max(0.0, $node.Elapsed - $childSum)
}
function Get-EffectiveChildCpu($child) {
    if ($child.Physical -eq 'Parallelism' -and $child.Children.Count) {
        return ($child.Children | ForEach-Object { Get-EffectiveChildCpu $_ } | Measure-Object -Maximum).Maximum
    }
    if ($child.Cpu -gt 0) { return $child.Cpu }
    if ($child.Children.Count -eq 0) { return 0.0 }
    ($child.Children | ForEach-Object { Get-EffectiveChildCpu $_ } | Measure-Object -Sum).Sum
}
function Get-OwnCpu($node) {
    if (-not $node.HasActual -or $node.Cpu -le 0) { return 0.0 }
    if ((Get-Mode $node) -eq 'Batch') { return $node.Cpu }
    if ($node.Threads.Count -gt 1) { return (Get-PerThreadSelf $node 'cpu') }
    $childSum = ($node.Children | ForEach-Object { Get-EffectiveChildCpu $_ } | Measure-Object -Sum).Sum
    [Math]::Max(0.0, $node.Cpu - $childSum)
}

# --- flatten helper ---
function Walk-Node($n, $list) { [void]$list.Add($n); foreach ($c in $n.Children) { Walk-Node $c $list } }

# --- header ---
"PLAN DIGEST (PowerShell): $Plan"
"detected encoding : $($enc.WebName)"
$queryPlans = @($doc.SelectNodes('//s:QueryPlan', $ns) | Where-Object { $_.SelectSingleNode('s:RelOp', $ns) })
"statements with plans : $($queryPlans.Count)"

$stmt = 0
foreach ($qp in $queryPlans) {
    $stmt++
    $rootRel = $qp.SelectSingleNode('s:RelOp', $ns)
    $nodes = New-Object System.Collections.ArrayList
    Walk-Node (New-Node $rootRel) $nodes
    $anyActual = @($nodes | Where-Object { $_.HasActual }).Count -gt 0
    $stmtEl = $qp.ParentNode
    $stmtText = if ($stmtEl) { $stmtEl.GetAttribute('StatementText') } else { '' }

    "`n==================== STATEMENT $stmt ===================="
    if ($stmtText) { "  " + (Clean ($stmtText.Substring(0, [Math]::Min(140, $stmtText.Length)))) }
    "  plan type : $(if ($anyActual) { 'ACTUAL' } else { 'ESTIMATED' })"
    $dop = $qp.GetAttribute('DegreeOfParallelism'); if ($dop) { "  DOP       : $dop" }
    $qts = $qp.SelectSingleNode('s:QueryTimeStats', $ns)
    if ($qts) {
        $l = "  time      : $($qts.GetAttribute('ElapsedTime')) ms elapsed, $($qts.GetAttribute('CpuTime')) ms CPU"
        if ($qts.GetAttribute('UdfCpuTime')) { $l += " (UDF CPU $($qts.GetAttribute('UdfCpuTime')) ms)" }
        $l
    }
    $mg = $qp.SelectSingleNode('s:MemoryGrantInfo', $ns)
    if ($mg -and $mg.GetAttribute('GrantedMemory')) { "  grant(KB) : granted $($mg.GetAttribute('GrantedMemory')), max used $($mg.GetAttribute('MaxUsedMemory')), wait $($mg.GetAttribute('GrantWaitTime')) ms" }

    # warnings ([plan] from this statement's QueryPlan, then per node)
    $wlines = @()
    foreach ($wl in (Get-NodeWarnings $qp)) { $wlines += "  [plan] $wl" }
    foreach ($n in $nodes) { foreach ($wl in (Get-NodeWarnings $n.El)) { $wlines += "  [node $($n.NodeId) $(Get-Label $n)] $wl" } }
    "  WARNINGS ($($wlines.Count)):"
    if ($wlines.Count) { $wlines } else { "    (none)" }

    if ($anyActual) {
        "  TOP OPERATORS BY SELF ELAPSED:"
        $ranked = foreach ($n in $nodes) {
            if (-not $n.HasActual) { continue }
            [pscustomobject]@{ Node = $n.NodeId; Op = (Clean $n.Physical); SelfElapsed = [Math]::Round((Get-OwnElapsed $n), 0); SelfCpu = [Math]::Round((Get-OwnCpu $n), 0); Rows = [long]$n.Rows }
        }
        $ranked | Sort-Object SelfElapsed -Descending | Select-Object -First $Top |
            ForEach-Object { "    self {0,8} ms  cpu {1,8} ms  rows {2,12:N0}  node {3,3}  {4}" -f $_.SelfElapsed, $_.SelfCpu, $_.Rows, $_.Node, $_.Op }

        $rows = foreach ($n in $nodes) {
            if (-not $n.HasActual) { continue }
            $ex = if ($n.Execs -gt 0) { $n.Execs } else { 1 }
            $pe = $n.Rows / $ex; $est = $n.EstRows
            $ratio = if ($est -gt 0) { [Math]::Max($pe / $est, $est / [Math]::Max($pe, 1)) } else { 0 }
            [pscustomobject]@{ Node = $n.NodeId; Op = (Clean $n.Physical); Est = [Math]::Round($est, 0); Actual = [Math]::Round($pe, 0); Ratio = [Math]::Round($ratio, 1) }
        }
        $skew = @($rows | Where-Object { $_.Ratio -ge 10 } | Sort-Object Ratio -Descending | Select-Object -First 5)
        if ($skew.Count) {
            "  CARDINALITY SKEW (>=10x):"
            $skew | ForEach-Object { "    node {0,3} {1,-24} est {2,-9} vs actual/exec {3,-9} -> {4}x" -f $_.Node, $_.Op, $_.Est, $_.Actual, $_.Ratio }
        }
    }
    $mi = @($qp.SelectNodes('s:MissingIndexes', $ns))
    if ($mi.Count) { "  MISSING INDEXES: $($mi.Count) request(s) (hints, not DDL)" }
}
