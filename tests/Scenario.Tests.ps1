# The whole engine on the synthetic Dev and Test (tests/support/SyntheticScenario.ps1): compare,
# plan, dry run, apply, the check afterwards, rollback, and runs split over time-budgeted slices.

BeforeAll {
    . (Join-Path $PSScriptRoot 'support/TestSupport.ps1')
}

Describe 'Compare' {
    BeforeAll {
        $s = New-CcSyntheticScenario
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $rows = Get-CcAllRows $diff
    }

    It 'pairs records by what they are, not by GUID' {
        (Get-CcDiffRow $diff msdyn_operatinghour 'Office hours').status | Should -Be 'Equal'
        (Get-CcDiffRow $diff queue 'Billing queue').status | Should -Be 'Equal'
        (Get-CcDiffRow $diff msdyn_sessiontemplate 'Chat session').status | Should -Be 'Equal'
    }

    It 'sees a ruleset as unchanged when its definition points at the same records under other GUIDs' {
        (Get-CcDiffRow $diff msdyn_decisionruleset 'Billing route').status | Should -Be 'Equal'
    }

    It 'lists exactly the setting that changed, by its label' {
        $r = Get-CcDiffRow $diff msdyn_liveworkstream 'Billing chat'
        $r.status | Should -Be 'Changed'
        @($r.fields).Count | Should -Be 1
        $r.fields[0].label | Should -Be 'Capacity'
        $r.fields[0].source | Should -Be '2'
        $r.fields[0].target | Should -Be '1'
    }

    It 'compares multi-select choices such as allowed presences, whatever their order' {
        $wsPlan = $diff._context.TablePlans['msdyn_liveworkstream']
        $wsPlan.SourceSchema.Attributes['msdyn_allowedpresences'].Type | Should -Be 'MultiSelectPicklist'
        $wsPlan.DataColumns | Should -Contain 'msdyn_allowedpresences'
        (Get-CcDiffRow $diff msdyn_liveworkstream 'Billing chat').fields.label | Should -Not -Contain 'Allowed Presences'
    }

    It 'tells duplicate names apart with the tie-breaker on both sides' {
        $cap = @(Get-CcDiffRow $diff msdyn_capacityprofile 'Chat capacity')
        @($cap.status | Sort-Object) | Should -Be @('Equal', 'MissingInTarget')
    }

    It 'never pairs records it cannot tell apart' {
        $weekend = Get-CcDiffRow $diff msdyn_operatinghour 'Weekend'
        $weekend.status | Should -Be 'Ambiguous'
        $weekend.note | Should -Match '2 records in the source'
    }

    It 'takes identical copies as one record' {
        $vip = @(Get-CcDiffRow $diff msdyn_octag 'VIP')
        $vip.Count | Should -Be 1
        $vip[0].status | Should -Be 'MissingInTarget'
        $vip[0].note | Should -Match '2 identical copies'
    }

    It 'reports what only the target has, and leaves personal queues out' {
        (Get-CcDiffRow $diff msdyn_octag 'Old tag').status | Should -Be 'ExtraInTarget'
        @(Get-CcDiffRow $diff queue '<Peter>').Count | Should -Be 0
    }

    It 'finds a changed step under an unchanged routing configuration' {
        (Get-CcDiffRow $diff msdyn_routingconfiguration 'Contact center routing configuration' 'Billing chat').status | Should -Be 'Equal'
        $step = Get-CcDiffRow $diff msdyn_routingconfigurationstep 'Route to queue' 'Billing chat › Contact center routing configuration'
        $step.status | Should -Be 'Changed'
        $step.fields.label | Should -Be @('Rule set')
    }

    It 'gives every dependency a real record (no phantom "needs a ,")' {
        $deps = @($rows | ForEach-Object { $_.dependsOn })
        $deps.Count | Should -BeGreaterThan 0
        @($deps | Where-Object { -not $_ -or -not $_.table -or -not $_.matchKey -or -not $_.label }).Count | Should -Be 0
        @((Get-CcDiffRow $diff msdyn_cannedmessage 'Greeting').dependsOn).Count | Should -Be 0
    }

    It 'flags what has to be set up per environment' {
        @($diff.detectOnly | ForEach-Object { "$($_.type):$($_.record)" }) | Should -Be @('channelAccount:Mortgage WhatsApp')
    }

    It 'finds the many-to-many links: quick replies on workstreams, tags on quick replies' {
        $links = @($diff.tables | Where-Object table -eq 'msdyn_msdyn_cannedmessage_liveworkstream')
        $links.Count | Should -Be 1
        $links[0].label | Should -Be 'Quick replies on workstreams'
        @($links[0].records | ForEach-Object { "$($_.context) > $($_.displayName) $($_.status)" } | Sort-Object) | Should -Be @('Billing chat > Greeting MissingInTarget', 'Mortgage chat > Greeting MissingInTarget')
        $tags = @($diff.tables | Where-Object table -eq 'msdyn_msdyn_cannedmessage_msdyn_octag')
        @($tags[0].records | ForEach-Object { "$($_.context) > $($_.displayName)" }) | Should -Be @('Greeting > Escalated')
    }

    It 'finds nothing to move between an environment and itself' {
        $self = @((New-CcFakeEnvironment a A $s.Dev), (New-CcFakeEnvironment b B $s.Dev))
        $d = Compare-CcConfig -Environments $self -SourceId a -TargetId b 6>$null
        $d.summary.missingInTarget | Should -Be 0
        $d.summary.changed | Should -Be 0
        $d.summary.extraInTarget | Should -Be 0
    }
}

Describe 'Plan' {
    BeforeAll {
        $s = New-CcSyntheticScenario
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $plan = New-CcPlan -Diff $diff 6>$null
        $op = { param($table, $name) $plan.operations | Where-Object { $_.table -eq $table -and $_.displayName -eq $name } | Select-Object -First 1 }
    }

    It 'blocks only what cannot be written, each with its reason' {
        @($plan.operations | Where-Object status -eq 'blocked' | ForEach-Object displayName | Sort-Object) | Should -Be @('ChatGPT notification', 'GPT chat', 'Mortgage WhatsApp')
        (& $op msdyn_liveworkstream 'GPT chat').blockers.code | Should -Be @('managedMissing')
        (& $op msdyn_ocwhatsappchannelnumber 'Mortgage WhatsApp').blockers.code | Should -Contain 'external'
    }

    It 'shows a record from a managed solution, but blocks it with the reason' {
        $row = Get-CcDiffRow $diff msdyn_notificationtemplate 'ChatGPT notification'
        $row.status | Should -Be 'MissingInTarget'
        $row.managed | Should -BeTrue
        $row.note | Should -Match 'managed solution'
        (& $op msdyn_notificationtemplate 'ChatGPT notification').blockers.code | Should -Be @('managed')
        (& $op msdyn_notificationtemplate 'ChatGPT notification').autoIncluded | Should -BeFalse
    }

    It 'plans records without dependencies as ready' {
        (& $op msdyn_cannedmessage 'Greeting').status | Should -Be 'ready'
        @((& $op msdyn_cannedmessage 'Greeting').dependencies).Count | Should -Be 0
        (& $op msdyn_octag 'Escalated').status | Should -Be 'ready'
    }

    It 'never changes a decision contract that already exists' {
        (& $op msdyn_decisioncontract 'Billing contract').op | Should -Be 'skip-existing'
    }

    It 'links a lookup to a table written later at the end' {
        $dq = (& $op msdyn_liveworkstream 'Mortgage chat').dependencies | Where-Object { $_.label -eq "queue 'Mortgage queue'" }
        $dq.state | Should -Be 'linkedLater'
    }

    It 'adds everything a selected record needs' {
        $diffStep = Get-CcDiffRow $diff msdyn_routingconfigurationstep 'Route to queue' 'Mortgage chat › Contact center routing configuration'
        $p = New-CcPlan -Diff $diff -Selection @(@{ table = 'msdyn_routingconfigurationstep'; matchKey = $diffStep.matchKey }) 6>$null
        $names = @($p.operations | ForEach-Object displayName)
        foreach ($n in 'Route to queue', 'Contact center routing configuration', 'Mortgage chat', 'Mortgage route', 'Mortgage queue', 'Mortgage contract', 'Mortgages', 'Mortgage session', 'Mortgage notification') {
            $names | Should -Contain $n
        }
        $p.summary.blocked | Should -Be 0
        @($p.operations | Where-Object autoIncluded).Count | Should -Be ($p.operations.Count - 1)
    }

    It 'plans nothing for an empty selection, and everything only when no selection is given' {
        $none = New-CcPlan -Diff $diff -Selection @() 6>$null
        @($none.operations).Count | Should -Be 0
        $all = New-CcPlan -Diff $diff 6>$null
        @($all.operations).Count | Should -Be @($plan.operations).Count
    }

    It 'offers the fix when a needed record is left out' {
        $diffStep = Get-CcDiffRow $diff msdyn_routingconfigurationstep 'Route to queue' 'Mortgage chat › Contact center routing configuration'
        $p = New-CcPlan -Diff $diff -Selection @(@{ table = 'msdyn_routingconfigurationstep'; matchKey = $diffStep.matchKey }) -IncludeDependencies $false 6>$null
        $b = $p.operations[0].blockers | Where-Object code -eq 'missingDependency'
        @($b).Count | Should -BeGreaterThan 0
        @($b | Where-Object { $_.fix.action -eq 'include' }).Count | Should -Be @($b).Count
    }
}

Describe 'Dry run' {
    BeforeAll {
        $s = New-CcSyntheticScenario
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $plan = New-CcPlan -Diff $diff 6>$null
        $result = Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode dryRun -Selection (Get-CcSelection $plan)
    }

    It 'writes nothing' {
        $s.Test.Writes.Count | Should -Be 0
    }

    It 'goes through every write and fails none' {
        $run = $result.Run
        $run.summary.failed | Should -Be 0
        $run.summary.skipped | Should -Be 0
        $run.summary.created | Should -Be @($plan.operations | Where-Object { $_.status -eq 'ready' -and $_.op -eq 'create' }).Count
        $run.summary.linked | Should -Be 6   # 3 lookups set at the end, 3 quick-reply links
        $run.verification | Should -BeNullOrEmpty
    }
}

Describe 'Apply, check afterwards and roll back' {
    BeforeAll {
        $s = New-CcSyntheticScenario
        $before = Copy-CcFakeOrg $s.Test -Url 'https://contoso-test-before.crm4.dynamics.com'
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test, $before | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $plan = New-CcPlan -Diff $diff 6>$null
        $result = Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode apply -Selection (Get-CcSelection $plan)
        $run = $result.Run
        $after = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
    }

    It 'writes every ready record and fails none' {
        $run.summary.failed | Should -Be 0
        $run.summary.skipped | Should -Be 0
        $run.summary.blocked | Should -Be 3
        $run.state | Should -Be 'PartiallyFailed'
    }

    It 'checks every record it wrote and finds each the same as the source' {
        $v = $run.verification
        $v.state | Should -Be 'Verified'
        $v.checked | Should -Be @($run.items | Where-Object { $_.outcome -in 'created', 'updated', 'linked' } | ForEach-Object { "$($_.table)|$($_.matchKey)" } | Select-Object -Unique).Count
        $v.matched | Should -Be $v.checked
        @($v.differences).Count | Should -Be 0
        @($v.added).Count | Should -Be 0
    }

    It 'leaves only the blocked records to move' {
        $plan2 = New-CcPlan -Diff $after 6>$null
        @($plan2.operations | Where-Object op -ne 'skip-existing' | ForEach-Object displayName | Sort-Object) | Should -Be @('ChatGPT notification', 'GPT chat', 'Mortgage WhatsApp')
    }

    It "rewrites a ruleset's embedded GUIDs to the target's records" {
        $route = $s.Test.Tables['msdyn_decisionruleset'].Rows | Where-Object msdyn_uniquename -eq 'contoso_mortgage_route'
        $queue = $s.Test.Tables['queue'].Rows | Where-Object name -eq 'Mortgage queue'
        $route.msdyn_rulesetdefinition | Should -Match $queue.queueid
        $route.msdyn_rulesetdefinition | Should -Not -Match $s.Ids.dev.mortgageQueue
    }

    It 'links the quick replies to their workstreams and tags' {
        $wsLinks = @($s.Test.Tables['msdyn_msdyn_cannedmessage_liveworkstream'].Rows)
        $wsLinks.Count | Should -Be 2
        $greeting = $s.Test.Tables['msdyn_cannedmessage'].Rows | Where-Object msdyn_title -eq 'Greeting'
        $billing = $s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Billing chat'
        @($wsLinks | Where-Object { $_.msdyn_cannedmessageid -eq $greeting.msdyn_cannedmessageid -and $_.msdyn_liveworkstreamid -eq $billing.msdyn_liveworkstreamid }).Count | Should -Be 1
        @($s.Test.Tables['msdyn_msdyn_cannedmessage_msdyn_octag'].Rows).Count | Should -Be 1
        @($after.tables | Where-Object { $_.table -like 'msdyn_msdyn_*' } | ForEach-Object { $_.records } | Where-Object status -ne 'Equal').Count | Should -Be 0
    }

    It "copies a workstream's allowed presences" {
        ($s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Mortgage chat').msdyn_allowedpresences | Should -Be '192360000,192360001'
    }

    It 'sets the links to later tables in the final pass' {
        $ws = $s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Mortgage chat'
        $queue = $s.Test.Tables['queue'].Rows | Where-Object name -eq 'Mortgage queue'
        $ws._msdyn_defaultqueue_value | Should -Be $queue.queueid
    }

    It 'writes each ruleset with an update body the second time' {
        $second = @($s.Test.Writes | Where-Object { $_.Set -eq 'msdyn_decisionrulesets' -and $_.Method -eq 'Patch' })
        $second.Count | Should -Be 1
        $second[0].Body.Contains('msdyn_uniquename') | Should -BeFalse
    }

    It 'puts the target back exactly as it was when rolled back' {
        $store = @{ Run = $run }
        Invoke-CcRollbackJob -Environments $s.Envs -SnapshotPath $result.SnapshotPath -LoadRun { $store.Run | ConvertTo-Json -Depth 40 | ConvertFrom-Json } -SaveRun { param($r) $store.Run = $r }
        $store.Run.state | Should -Be 'RolledBack'
        $store.Run.cleanup.deleted | Should -Be $run.summary.created
        @($store.Run.cleanup.unresolved).Count | Should -Be 0

        $envs = @((New-CcFakeEnvironment before Before $before), (New-CcFakeEnvironment test Test $s.Test))
        $d = Compare-CcConfig -Environments $envs -SourceId before -TargetId test 6>$null
        $d.summary.missingInTarget | Should -Be 0
        $d.summary.extraInTarget | Should -Be 0
        $d.summary.changed | Should -Be 0
    }
}

Describe 'Copies that differ only in spaces around a text' {
    It 'takes them as one record, not as two it cannot tell apart' {
        $s = New-CcSyntheticScenario
        Add-CcFakeRecord $s.Dev msdyn_cannedmessage @{ msdyn_title = 'Benefits'; msdyn_locale_field = 1033; msdyn_message = "Register for an account.`n" } | Out-Null
        Add-CcFakeRecord $s.Dev msdyn_cannedmessage @{ msdyn_title = 'Benefits'; msdyn_locale_field = 1033; msdyn_message = 'Register for an account.' } | Out-Null
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $rows = @(Get-CcDiffRow $diff msdyn_cannedmessage 'Benefits')
        $rows.Count | Should -Be 1
        $rows[0].status | Should -Be 'MissingInTarget'
        $rows[0].note | Should -Match '2 identical copies'
    }
}

Describe 'Timeout rules' {
    BeforeAll {
        $s = New-CcSyntheticScenario -TimeoutRules
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $links = @($diff.tables | Where-Object table -eq 'msdyn_ocautomatedactionrulesmapping' | ForEach-Object records)
        $mine = @($links | Where-Object context -eq 'Mortgage chat')
        $plan = New-CcPlan -Diff $diff -Selection @($mine | ForEach-Object { @{ table = 'msdyn_ocautomatedactionrulesmapping'; matchKey = $_.matchKey } }) 6>$null
        $run = (Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode apply -Selection (Get-CcSelection $plan)).Run
    }

    It 'compares the rules by name and their links by workstream and rule' {
        (Get-CcDiffRow $diff msdyn_ocautomatedactionrule 'Billing reminder').status | Should -Be 'Equal'
        (Get-CcDiffRow $diff msdyn_ocautomatedactionrule 'Mortgage reminder').status | Should -Be 'MissingInTarget'
        ($links | Where-Object context -eq 'Billing chat').status | Should -Be 'Equal'
        @($mine.displayName | Sort-Object) | Should -Be @('Mortgage close', 'Mortgage reminder')
        @($mine.status | Select-Object -Unique) | Should -Be @('MissingInTarget')
    }

    It 'puts a link under its workstream, so ticking the workstream brings its timeout rules' {
        foreach ($l in $mine) {
            $ws = $l.dependsOn | Where-Object table -eq 'msdyn_liveworkstream'
            $ws.deferred | Should -BeFalse
            ($l.dependsOn | Where-Object table -eq 'msdyn_ocautomatedactionrule').deferred | Should -BeFalse
        }
    }

    It 'plans the links with the rules and the workstream they need' {
        @($plan.operations | Where-Object status -eq 'blocked').Count | Should -Be 0
        $plan.operations.displayName | Should -Contain 'Mortgage chat'
        @($plan.operations | Where-Object table -eq 'msdyn_ocautomatedactionrule' | ForEach-Object displayName | Sort-Object) | Should -Be @('Mortgage close', 'Mortgage reminder')
    }

    It "compares a rule's messages by rule and language, and leaves out others" {
        $texts = @($diff.tables | Where-Object table -eq 'msdyn_oclocalizationdata' | ForEach-Object records)
        $seen = @($texts | ForEach-Object { "$($_.context)|$($_.displayName)|$($_.status)" })
        $seen.Count | Should -Be 3
        $seen | Should -Contain 'Billing reminder|Are you still there?|Equal'
        $seen | Should -Contain 'Mortgage reminder|Are you still there? This chat closes in 5 minutes.|MissingInTarget'
        $seen | Should -Contain 'Mortgage reminder|¿Sigue ahí? Este chat se cerrará en 5 minutos.|MissingInTarget'
    }

    It 'brings the messages along with their rule, without them being ticked' {
        $texts = @($plan.operations | Where-Object table -eq 'msdyn_oclocalizationdata')
        $texts.Count | Should -Be 2
        @($texts.status | Select-Object -Unique) | Should -Be @('ready')
        @($texts.autoIncluded | Select-Object -Unique) | Should -Be @($true)
    }

    It "writes the messages naming the target's own rule" {
        $rule = $s.Test.Tables['msdyn_ocautomatedactionrule'].Rows | Where-Object msdyn_name -eq 'Mortgage reminder'
        $rows = @($s.Test.Tables['msdyn_oclocalizationdata'].Rows | Where-Object { $_.msdyn_entityrecordid -eq $rule.msdyn_ocautomatedactionruleid })
        @($rows.msdyn_languagecode | Sort-Object) | Should -Be @(1033, 1034)
        ($rows | Where-Object msdyn_languagecode -eq 1034).msdyn_localizedtext | Should -Be '¿Sigue ahí? Este chat se cerrará en 5 minutos.'
        @($rows.msdyn_entityname | Select-Object -Unique) | Should -Be @('msdyn_ocautomatedactionrule')
        @($s.Test.Tables['msdyn_oclocalizationdata'].Rows | Where-Object msdyn_localizedtext -match 'deleted rule|Please wait').Count | Should -Be 0
    }

    It "writes the rules and links them to the target's own workstream and queue" {
        $run.summary.failed | Should -Be 0
        $ws = $s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Mortgage chat'
        $close = $s.Test.Tables['msdyn_ocautomatedactionrule'].Rows | Where-Object msdyn_name -eq 'Mortgage close'
        $queue = $s.Test.Tables['queue'].Rows | Where-Object name -eq 'Mortgage queue'
        $close.msdyn_eventinterval | Should -Be 10
        $close._msdyn_targetqueue_value | Should -Be $queue.queueid
        $rows = @($s.Test.Tables['msdyn_ocautomatedactionrulesmapping'].Rows | Where-Object _msdyn_liveworkstreamid_value -eq $ws.msdyn_liveworkstreamid)
        $rows.Count | Should -Be 2
        $rows._msdyn_automatedactionruleid_value | Should -Contain $close.msdyn_ocautomatedactionruleid
        $run.verification.state | Should -Be 'Verified'
    }
}

Describe 'Outbound and inbound profiles' {
    BeforeAll {
        $s = New-CcSyntheticScenario -Profiles
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $sel = @(foreach ($n in 'Outbound profile', 'Inbound voice') { @{ table = 'msdyn_liveworkstream'; matchKey = (Get-CcDiffRow $diff msdyn_liveworkstream $n).matchKey } }) +
               @(foreach ($n in 'Outbound voice', 'Inbound voice line') { @{ table = 'msdyn_ocvoicechannelsetting'; matchKey = (Get-CcDiffRow $diff msdyn_ocvoicechannelsetting $n).matchKey } })
        $plan = New-CcPlan -Diff $diff -Selection $sel 6>$null
        $op = { param($name) $plan.operations | Where-Object displayName -eq $name }
    }

    It 'blocks creating a profile, whose phone number cannot come along, and its voice setting' {
        (& $op 'Outbound profile').blockers.code | Should -Be @('profileNumber')
        (& $op 'Outbound profile').blockers[0].message | Should -Match 'Outbound and inbound profiles'
        (& $op 'Outbound voice').blockers.code | Should -Contain 'profileNumber'
    }

    It 'still moves an inbound voice workstream, whose number is assigned in the target afterwards' {
        (& $op 'Inbound voice').status | Should -Be 'ready'
        (& $op 'Inbound voice line').status | Should -Be 'ready'
    }
}

Describe 'Records a solution import already brought to the target' {
    BeforeAll {
        $s = New-CcSyntheticScenario -SolutionCopies
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $method = Get-CcDiffRow $diff msdyn_assignmentconfiguration 'Billing assignment'
        $plan = New-CcPlan -Diff $diff -Selection @(@{ table = 'msdyn_assignmentconfiguration'; matchKey = $method.matchKey }) 6>$null
        $result = Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode apply -Selection (Get-CcSelection $plan)
        $run = $result.Run
        function Get-TestMethod { Get-CcFakeRow $s.Test.Tables['msdyn_assignmentconfiguration'] $s.Ids.test.billingMethod }
    }

    It 'pairs them by unique name, though the name and queue differ' {
        $method.status | Should -Be 'Changed'
        @($method.fields.label) | Should -Contain 'Queue'
        @($method.fields.name) | Should -Contain 'msdyn_name'
        @($method.fields.name) | Should -Not -Contain 'msdyn_uniquename'
    }

    It 'pairs what sits under them too' {
        (Get-CcDiffRow $diff msdyn_assignmentconfigurationstep 'Inbound only').status | Should -Be 'Equal'
    }

    It 'pairs a record the target has under the same id, renamed since, instead of creating a second one' {
        $q = Get-CcDiffRow $diff queue 'Mortgage queue'
        $q.status | Should -Be 'Changed'
        @($q.fields.name) | Should -Be @('name')
        @(Get-CcDiffRow $diff queue 'Mortgage').Count | Should -Be 0
    }

    It 'leaves another record with the same old name alone' {
        @(Get-CcDiffRow $diff msdyn_assignmentconfiguration 'Inbound only' | Where-Object status -eq 'ExtraInTarget').Count | Should -Be 1
    }

    It 'plans an update, and says it lands on a managed record' {
        $op = $plan.operations | Where-Object table -eq 'msdyn_assignmentconfiguration'
        $op.op | Should -Be 'update'
        $op.status | Should -Be 'ready'
        @($op.warnings) -join ' ' | Should -Match 'managed solution'
    }

    It 'gives the record its name and queue, and checks it' {
        $run.summary.failed | Should -Be 0
        (Get-TestMethod).msdyn_name | Should -Be 'Billing assignment'
        (Get-TestMethod)._msdyn_queueid_value | Should -Be $s.Ids.test.billingQueue
        $run.verification.state | Should -Be 'Verified'
    }

    It 'takes the name and queue away again when rolled back' {
        $store = @{ Run = $run }
        Invoke-CcRollbackJob -Environments $s.Envs -SnapshotPath $result.SnapshotPath -LoadRun { $store.Run | ConvertTo-Json -Depth 40 | ConvertFrom-Json } -SaveRun { param($r) $store.Run = $r }
        @($store.Run.cleanup.unresolved).Count | Should -Be 0
        (Get-TestMethod).msdyn_name | Should -Be 'Inbound only'
        (Get-TestMethod)._msdyn_queueid_value | Should -BeNullOrEmpty
    }
}

Describe 'Record routing intake rules' {
    BeforeAll {
        $s = New-CcSyntheticScenario -RecordRouting
        $before = Copy-CcFakeOrg $s.Test -Url 'https://contoso-test-before.crm4.dynamics.com'
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test, $before | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $mortgage = Get-CcDiffRow $diff intakerule 'Mortgage cases'
        $plan = New-CcPlan -Diff $diff -Selection @(@{ table = 'intakerule'; matchKey = $mortgage.matchKey }) 6>$null
        $dry = (Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode dryRun -Selection (Get-CcSelection $plan)).Run
        $result = Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode apply -Selection (Get-CcSelection $plan)
        $run = $result.Run
        function Get-TestIntakeRules {
            $hub = @($s.Test.Tables['msdyn_masterentityroutingconfiguration'].Rows)[0]
            $rs = Get-CcFakeRow $s.Test.Tables['msdyn_decisionruleset'] $hub._msdyn_rulesetid_value
            @(([xml]$rs.msdyn_rulesetdefinition).SelectNodes('//rules/rule'))
        }
    }

    It 'compares the rules one by one, by name, under their hub' {
        (Get-CcDiffRow $diff intakerule 'Billing cases').status | Should -Be 'Equal'
        $mortgage.status | Should -Be 'MissingInTarget'
        $mortgage.context | Should -Be 'Case routing hub'
        (Get-CcDiffRow $diff intakerule 'Test cases').status | Should -Be 'ExtraInTarget'
    }

    It 'does not offer the intake ruleset itself, which holds every workstream''s rules, as a ruleset' {
        @(Get-CcDiffRow $diff msdyn_decisionruleset 'Case decision ruleset').Count | Should -Be 0
    }

    It 'puts a rule under the workstream it routes to, and needs the hub' {
        $mortgage.dependsOn[0].table | Should -Be 'msdyn_liveworkstream'
        $mortgage.dependsOn[0].label | Should -Match 'Mortgage chat'
        $mortgage.dependsOn[0].deferred | Should -BeFalse
        $mortgage.dependsOn.table | Should -Contain 'msdyn_masterentityroutingconfiguration'
    }

    It 'plans the rule after the new workstream it routes to' {
        $op = $plan.operations | Where-Object table -eq 'intakerule'
        $op.status | Should -Be 'ready'
        $op.op | Should -Be 'create'
        ($op.dependencies | Where-Object table -eq 'msdyn_liveworkstream').state | Should -Be 'createdEarlier'
        $plan.operations.displayName | Should -Contain 'Mortgage chat'
    }

    It 'dry-runs the merge' {
        ($dry.items | Where-Object table -eq 'intakerule').outcome | Should -Be 'wouldCreate'
        $dry.summary.failed | Should -Be 0
    }

    It "merges the rule into the target's ruleset after the rule before it, keeping the target's own" {
        $run.summary.failed | Should -Be 0
        ($run.items | Where-Object table -eq 'intakerule').outcome | Should -Be 'created'
        @(Get-TestIntakeRules | ForEach-Object { $_.GetAttribute('name') }) | Should -Be @('Test cases', 'Billing cases', 'Mortgage cases')
    }

    It "routes the rule to the target's own copy of the workstream" {
        $ws = $s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Mortgage chat'
        $xml = (Get-TestIntakeRules | Where-Object { $_.GetAttribute('name') -eq 'Mortgage cases' }).OuterXml
        $xml | Should -Match $ws.msdyn_liveworkstreamid
        $xml | Should -Not -Match $s.Ids.dev.mortgageChat
    }

    It 'checks the rule afterwards and finds it the same as the source' {
        $run.verification.state | Should -Be 'Verified'
        $run.verification.checked | Should -Be $run.verification.matched
    }

    It 'puts the target back exactly as it was when rolled back' {
        $store = @{ Run = $run }
        Invoke-CcRollbackJob -Environments $s.Envs -SnapshotPath $result.SnapshotPath -LoadRun { $store.Run | ConvertTo-Json -Depth 40 | ConvertFrom-Json } -SaveRun { param($r) $store.Run = $r }
        @($store.Run.cleanup.unresolved).Count | Should -Be 0
        @(Get-TestIntakeRules | ForEach-Object { $_.GetAttribute('name') }) | Should -Be @('Test cases', 'Billing cases')
        $envs = @((New-CcFakeEnvironment before Before $before), (New-CcFakeEnvironment test Test $s.Test))
        $d = Compare-CcConfig -Environments $envs -SourceId before -TargetId test 6>$null
        $d.summary.missingInTarget + $d.summary.extraInTarget + $d.summary.changed | Should -Be 0
    }
}

Describe 'Runs split over time-budgeted slices' {
    BeforeAll {
        $s = New-CcSyntheticScenario
        # Every Web API call takes a virtual second: a compare is about a minute (two after a schema
        # reload), so a two-minute slice ends mid-run and the check gets a slice of its own.
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test -LatencySeconds 1 | Out-Null
        $diff = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $plan = New-CcPlan -Diff $diff 6>$null
        $result = Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Mode apply -Selection (Get-CcSelection $plan) -TimeBudgetSeconds 120
        $run = $result.Run
    }

    It 'takes more than one slice and finishes' {
        $result.Slices | Should -BeGreaterThan 1
        $result.Finished | Should -BeTrue
        $run.phase | Should -Be 'done'
        $run.executions | Should -Be $result.Slices
    }

    It 'ends where a single run ends: everything written once, all of it checked' {
        $run.summary.failed | Should -Be 0
        $run.summary.blocked | Should -Be 3
        $run.verification.state | Should -Be 'Verified'
        $d = Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null
        $d.summary.ambiguous | Should -Be 1   # only Weekend, which was ambiguous in Dev to begin with
        @($s.Test.Tables['msdyn_liveworkstream'].Rows | Where-Object msdyn_name -eq 'Mortgage chat').Count | Should -Be 1
        @($s.Test.Tables['queue'].Rows | Where-Object name -eq 'Mortgage queue').Count | Should -Be 1
    }

    It 'keeps one item per record across slices' {
        $keys = @($run.items | Where-Object op -ne 'link' | ForEach-Object { "$($_.table)|$($_.matchKey)" })
        $keys.Count | Should -Be @($keys | Select-Object -Unique).Count
    }
}

Describe 'What the check afterwards reports' {
    It 'records Dataverse added on its own during the run' {
        $s = New-CcSyntheticScenario -ProvisionRoutingConfiguration
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $plan = New-CcPlan -Diff (Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null) 6>$null
        $v = (Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Selection (Get-CcSelection $plan)).Run.verification
        $added = @($v.added | ForEach-Object { "$($_.table):$($_.displayName)" })
        @($added | Where-Object { $_ -like 'msdyn_routingconfiguration:RC - Workstream: Mortgage chat (*' }).Count | Should -Be 1
        @($added | Where-Object { $_ -like 'msdyn_routingconfigurationstep:RCS - Workstream: Mortgage chat (*' }).Count | Should -Be 1
        @($added | Where-Object { $_ -like '*Old tag*' }).Count | Should -Be 0
    }

    It 'a write that Dataverse changed afterwards, with both values' {
        $s = New-CcSyntheticScenario
        $s.Test.OnWrite = { param($method, $set, $record) if ($set -eq 'queues' -and $method -eq 'Post') { $record.msdyn_priority = 99 } }
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $plan = New-CcPlan -Diff (Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null) 6>$null
        $v = (Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Selection (Get-CcSelection $plan)).Run.verification
        $v.state | Should -Be 'Differences'
        $v.matched | Should -Be ($v.checked - 1)
        $d = $v.differences[0]
        $d.displayName | Should -Be 'Mortgage queue'
        $d.status | Should -Be 'Changed'
        $d.fields[0].label | Should -Be 'Priority'
        "$($d.fields[0].source)|$($d.fields[0].target)" | Should -Be '2|99'
    }

    It 'a failed write with what Dataverse said, holding back only what depends on it' {
        $s = New-CcSyntheticScenario
        $s.Test.FailWhen = { param($method, $set, $body) if ($set -eq 'queues' -and $method -eq 'Post') { 'A queue with this name already exists.' } }
        Mount-CcFakeDataverse -Orgs $s.Dev, $s.Test | Out-Null
        $plan = New-CcPlan -Diff (Compare-CcConfig -Environments $s.Envs -SourceId dev -TargetId test 6>$null) 6>$null
        $run = (Invoke-CcTestRun -Environments $s.Envs -SourceId dev -TargetId test -Selection (Get-CcSelection $plan)).Run
        $failed = @($run.items | Where-Object outcome -eq 'failed')
        $failed.displayName | Should -Be @('Mortgage queue')
        $failed[0].message | Should -Be 'A queue with this name already exists.'
        # The ruleset embeds the queue; the default-queue link points at it. Unrelated records still go.
        (@($run.items | Where-Object { $_.displayName -eq 'Mortgage route' }).outcome) | Should -Be 'skipped'
        (@($run.items | Where-Object { $_.table -eq 'msdyn_cannedmessage' -and $_.displayName -eq 'Greeting' }).outcome) | Should -Be 'created'
        # Mortgage chat was created, but its default queue could not be linked: the check says so.
        $v = $run.verification
        $v.state | Should -Be 'Differences'
        @($v.differences).Count | Should -Be 1
        $v.differences[0].displayName | Should -Be 'Mortgage chat'
        "$($v.differences[0].fields[0].label)|$($v.differences[0].fields[0].source)|$($v.differences[0].fields[0].target)" | Should -Be "Default Queue|queue 'Mortgage queue'|(none)"
    }
}
