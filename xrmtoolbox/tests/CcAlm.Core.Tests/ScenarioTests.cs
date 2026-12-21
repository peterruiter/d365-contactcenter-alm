using System;
using System.Collections.Generic;
using System.Linq;
using CcAlm.Core.Engine;
using CcAlm.Core.Model;
using Xunit;

namespace CcAlm.Core.Tests
{
    static class T
    {
        public static RecordDiff Row(DiffModel d, string table, string name, string context = null) =>
            d.AllRecords.Where(r => r.Table == table && r.DisplayName == name && (context == null || r.Context == context)).ToList() is var rows && rows.Count > 0 ? rows[0] : null;

        public static List<RecordDiff> Rows(DiffModel d, string table, string name) => d.AllRecords.Where(r => r.Table == table && r.DisplayName == name).ToList();

        public static PlanOperation Op(Plan p, string table, string name) => p.Operations.FirstOrDefault(o => o.Table == table && o.DisplayName == name);

        public static RunResult Run(MigrationSession s, Plan p, bool dry, List<Snapshot> snapshots = null)
        {
            // A virtual clock: provisioning waits pass instantly.
            var now = DateTime.UtcNow;
            s.Now = () => now;
            s.Sleep = t => now += t;
            return s.Run(p, dry, saveSnapshot: snap => snapshots?.Add(snap));
        }
    }

    public class CompareTests
    {
        readonly Scenario _s = new Scenario();
        readonly DiffModel _diff;
        public CompareTests() { _diff = new MigrationSession(_s.Dev, _s.Test).Compare(); }

        [Fact]
        public void Pairs_records_by_what_they_are_not_by_guid()
        {
            Assert.Equal(RecordStatus.Equal, T.Row(_diff, "msdyn_operatinghour", "Office hours").Status);
            Assert.Equal(RecordStatus.Equal, T.Row(_diff, "queue", "Billing queue").Status);
            Assert.Equal(RecordStatus.Equal, T.Row(_diff, "msdyn_sessiontemplate", "Chat session").Status);
        }

        [Fact]
        public void A_ruleset_pointing_at_the_same_records_under_other_guids_is_the_same()
            => Assert.Equal(RecordStatus.Equal, T.Row(_diff, "msdyn_decisionruleset", "Billing route").Status);

        [Fact]
        public void Compares_multi_select_choices_such_as_allowed_presences_whatever_their_order()
        {
            Assert.Equal("MultiSelectPicklist", _diff.TablePlans["msdyn_liveworkstream"].SourceSchema.Attributes["msdyn_allowedpresences"].Type);
            Assert.Contains("msdyn_allowedpresences", _diff.TablePlans["msdyn_liveworkstream"].DataColumns);
            Assert.DoesNotContain(T.Row(_diff, "msdyn_liveworkstream", "Billing chat").Fields, f => f.Name == "msdyn_allowedpresences");
        }

        [Fact]
        public void Lists_exactly_the_setting_that_changed()
        {
            var r = T.Row(_diff, "msdyn_liveworkstream", "Billing chat");
            Assert.Equal(RecordStatus.Changed, r.Status);
            var f = Assert.Single(r.Fields);
            Assert.Equal("Capacity", f.Label);
            Assert.Equal("2", f.Source);
            Assert.Equal("1", f.Target);
        }

        [Fact]
        public void Tells_duplicate_names_apart_with_the_tie_breaker()
            => Assert.Equal(new[] { RecordStatus.Equal, RecordStatus.MissingInTarget }, T.Rows(_diff, "msdyn_capacityprofile", "Chat capacity").Select(r => r.Status).OrderBy(x => x));

        [Fact]
        public void Never_pairs_records_it_cannot_tell_apart()
        {
            var weekend = T.Row(_diff, "msdyn_operatinghour", "Weekend");
            Assert.Equal(RecordStatus.Ambiguous, weekend.Status);
            Assert.Contains("2 records in the source", weekend.Note);
        }

        [Fact]
        public void Takes_identical_copies_as_one_record()
        {
            var vip = Assert.Single(T.Rows(_diff, "msdyn_octag", "VIP"));
            Assert.Equal(RecordStatus.MissingInTarget, vip.Status);
            Assert.Contains("2 identical copies", vip.Note);
        }

        [Fact]
        public void Reports_target_only_records_and_leaves_personal_queues_out()
        {
            Assert.Equal(RecordStatus.ExtraInTarget, T.Row(_diff, "msdyn_octag", "Old tag").Status);
            Assert.Null(T.Row(_diff, "queue", "<Peter>"));
        }

        [Fact]
        public void Finds_a_changed_step_under_an_unchanged_routing_configuration()
        {
            Assert.Equal(RecordStatus.Equal, T.Row(_diff, "msdyn_routingconfiguration", "Contact center routing configuration", "Billing chat").Status);
            var step = T.Row(_diff, "msdyn_routingconfigurationstep", "Route to queue", "Billing chat › Contact center routing configuration");
            Assert.Equal(RecordStatus.Changed, step.Status);
            Assert.Equal(new[] { "Rule set" }, step.Fields.Select(f => f.Label));
        }

        [Fact]
        public void Every_dependency_is_a_real_record()
        {
            var deps = _diff.AllRecords.SelectMany(r => r.DependsOn).ToList();
            Assert.NotEmpty(deps);
            Assert.All(deps, d => { Assert.False(string.IsNullOrEmpty(d.Table)); Assert.False(string.IsNullOrEmpty(d.MatchKey)); Assert.False(string.IsNullOrEmpty(d.Label)); });
            Assert.Empty(T.Row(_diff, "msdyn_cannedmessage", "Greeting").DependsOn);
        }

        [Fact]
        public void Flags_what_has_to_be_set_up_per_environment()
            => Assert.Equal(new[] { "channelAccount:Mortgage WhatsApp" }, _diff.DetectOnly.Select(d => $"{d.Type}:{d.Record}"));

        [Fact]
        public void Finds_the_many_to_many_links()
        {
            var links = _diff.Tables.Single(t => t.Table == "msdyn_msdyn_cannedmessage_liveworkstream");
            Assert.Equal("Quick replies on workstreams", links.Label);
            Assert.Equal(new[] { "Billing chat › Greeting MissingInTarget", "Mortgage chat › Greeting MissingInTarget" }, links.Records.Select(r => $"{r.FullName} {r.Status}").OrderBy(x => x));
            Assert.Equal(new[] { "Greeting › Escalated" }, _diff.Tables.Single(t => t.Table == "msdyn_msdyn_cannedmessage_msdyn_octag").Records.Select(r => r.FullName));
        }

        [Fact]
        public void Finds_nothing_to_move_between_an_environment_and_itself()
        {
            var self = new MigrationSession(_s.Dev, _s.Dev.Copy("https://contoso-dev-copy.crm4.dynamics.com")).Compare();
            Assert.Equal(0, self.Summary.MissingInTarget + self.Summary.Changed + self.Summary.ExtraInTarget);
        }
    }

    public class PlanTests
    {
        readonly Scenario _s = new Scenario();
        readonly MigrationSession _session;
        readonly DiffModel _diff;
        readonly Plan _plan;
        public PlanTests()
        {
            _session = new MigrationSession(_s.Dev, _s.Test);
            _diff = _session.Compare();
            _plan = _session.BuildPlan(null);
        }

        [Fact]
        public void A_record_added_because_something_else_needs_it_says_which_record_that_is()
        {
            // One workstream on its own: what it needs comes along, and the plan says why it is there.
            var plan = _session.BuildPlan(new[] { T.Row(_diff, "msdyn_liveworkstream", "Mortgage chat").Ref }.ToList());
            var queue = T.Op(plan, "queue", "Mortgage queue");
            Assert.True(queue.AutoIncluded);
            Assert.Contains("workstream 'Mortgage chat'", queue.NeededBy);
            Assert.False(T.Op(plan, "msdyn_liveworkstream", "Mortgage chat").AutoIncluded);
        }

        [Fact]
        public void Blocks_only_what_cannot_be_written_each_with_its_reason()
        {
            Assert.Equal(new[] { "ChatGPT notification", "GPT chat", "Mortgage WhatsApp" }, _plan.Operations.Where(o => o.Status == "blocked").Select(o => o.DisplayName).OrderBy(x => x));
            Assert.Equal(new[] { "managedMissing" }, T.Op(_plan, "msdyn_liveworkstream", "GPT chat").Blockers.Select(b => b.Code));
            Assert.Contains("external", T.Op(_plan, "msdyn_ocwhatsappchannelnumber", "Mortgage WhatsApp").Blockers.Select(b => b.Code));
        }

        [Fact]
        public void Shows_a_record_from_a_managed_solution_but_blocks_it_with_the_reason()
        {
            var row = T.Row(_session.Diff, "msdyn_notificationtemplate", "ChatGPT notification");
            Assert.Equal(RecordStatus.MissingInTarget, row.Status);
            Assert.True(row.Managed);
            Assert.Contains("managed solution", row.Note);
            var op = T.Op(_plan, "msdyn_notificationtemplate", "ChatGPT notification");
            Assert.Equal(new[] { "managed" }, op.Blockers.Select(b => b.Code));
            Assert.False(op.AutoIncluded);
        }

        [Fact]
        public void Plans_records_without_dependencies_as_ready()
        {
            var g = T.Op(_plan, "msdyn_cannedmessage", "Greeting");
            Assert.Equal("ready", g.Status);
            Assert.Empty(g.Dependencies);
        }

        [Fact]
        public void Never_changes_a_decision_contract_that_already_exists()
            => Assert.Equal("skip-existing", T.Op(_plan, "msdyn_decisioncontract", "Billing contract").Op);

        [Fact]
        public void Links_a_lookup_to_a_later_table_at_the_end()
            => Assert.Equal("linkedLater", T.Op(_plan, "msdyn_liveworkstream", "Mortgage chat").Dependencies.Single(d => d.Label == "queue 'Mortgage queue'").State);

        [Fact]
        public void Adds_everything_a_selected_record_needs()
        {
            var step = T.Row(_diff, "msdyn_routingconfigurationstep", "Route to queue", "Mortgage chat › Contact center routing configuration");
            var p = _session.BuildPlan(new[] { step.Ref });
            var names = p.Operations.Select(o => o.DisplayName).ToList();
            foreach (var n in new[] { "Route to queue", "Contact center routing configuration", "Mortgage chat", "Mortgage route", "Mortgage queue", "Mortgage contract", "Mortgages", "Mortgage session", "Mortgage notification" })
                Assert.Contains(n, names);
            Assert.Equal(0, p.Summary.Blocked);
        }

        [Fact]
        public void Offers_the_fix_when_a_needed_record_is_left_out()
        {
            var step = T.Row(_diff, "msdyn_routingconfigurationstep", "Route to queue", "Mortgage chat › Contact center routing configuration");
            var p = _session.BuildPlan(new[] { step.Ref }, includeDependencies: false);
            var b = p.Operations[0].Blockers.Where(x => x.Code == "missingDependency").ToList();
            Assert.NotEmpty(b);
            Assert.All(b, x => Assert.NotNull(x.FixRef));
        }

        [Fact]
        public void Plans_nothing_for_an_empty_selection()
        {
            Assert.Empty(_session.BuildPlan(new string[0]).Operations);
            Assert.Equal(_plan.Operations.Count, _session.BuildPlan(null).Operations.Count);
        }
    }

    public class SelectionTests
    {
        readonly DiffModel _diff = new MigrationSession(new Scenario().Dev, new Scenario().Test).Compare();

        [Fact]
        public void Ticking_a_workstream_ticks_its_routing_steps_rulesets_and_queues()
        {
            var sel = new Selection(_diff);
            sel.Toggle(T.Row(_diff, "msdyn_liveworkstream", "Mortgage chat").Ref);
            var names = sel.Selected.Select(r => _diff.Find(r).FullName).ToList();
            foreach (var n in new[] { "Mortgage chat", "Mortgage chat › Contact center routing configuration", "Mortgage chat › Contact center routing configuration › Route to queue",
                                      "Mortgage route", "Mortgage queue", "Mortgage chat › CustomerTier" })
                Assert.Contains(n, names);
            Assert.DoesNotContain("Billing chat", names);
            // Its quick-reply link and the quick reply come along.
            Assert.Contains("Mortgage chat › Greeting", names);
            Assert.Contains("Greeting", names);
        }

        [Fact]
        public void Unticking_keeps_what_another_ticked_record_still_needs()
        {
            var sel = new Selection(_diff);
            sel.SelectAll();
            var all = sel.Selected.Count;
            sel.Toggle(T.Row(_diff, "msdyn_liveworkstream", "Mortgage chat").Ref);
            Assert.DoesNotContain(T.Row(_diff, "msdyn_liveworkstream", "Mortgage chat").Ref, sel.Selected);
            Assert.DoesNotContain(T.Row(_diff, "msdyn_routingconfiguration", "Contact center routing configuration", "Mortgage chat").Ref, sel.Selected);
            Assert.Contains(T.Row(_diff, "msdyn_liveworkstream", "Billing chat").Ref, sel.Selected);
            Assert.True(sel.Selected.Count < all);
        }
    }

    public class TimeoutRuleTests
    {
        [Fact]
        public void Timeout_rules_sit_under_their_workstream_move_with_it_and_point_at_the_targets_own_records()
        {
            var s = new Scenario(timeoutRules: true);
            var session = new MigrationSession(s.Dev, s.Test);
            var diff = session.Compare();
            const string rules = "msdyn_ocautomatedactionrule", links = "msdyn_ocautomatedactionrulesmapping";

            Assert.Equal(RecordStatus.Equal, T.Row(diff, rules, "Billing reminder").Status);
            Assert.Equal(RecordStatus.MissingInTarget, T.Row(diff, rules, "Mortgage reminder").Status);
            Assert.Equal(RecordStatus.Equal, T.Row(diff, links, "Billing reminder", "Billing chat").Status);
            var mine = diff.AllRecords.Where(r => r.Table == links && r.Context == "Mortgage chat").ToList();
            Assert.Equal(new[] { "Mortgage close", "Mortgage reminder" }, mine.Select(r => r.DisplayName).OrderBy(x => x));
            Assert.All(mine, l => Assert.Equal("msdyn_liveworkstream", l.DependsOn.Single(d => d.Owner).Table));

            // Ticking the workstream brings its timeout rule links and, through them, the rules.
            var sel = new Selection(diff);
            sel.Toggle(T.Row(diff, "msdyn_liveworkstream", "Mortgage chat").Ref);
            Assert.All(mine, l => Assert.Contains(l.Ref, sel.Selected));
            Assert.Contains(T.Row(diff, rules, "Mortgage close").Ref, sel.Selected);
            Assert.DoesNotContain(T.Row(diff, rules, "Billing reminder").Ref, sel.Selected);

            // A rule's messages, compared by rule and language; others are left out.
            const string texts = "msdyn_oclocalizationdata";
            var seen = diff.AllRecords.Where(r => r.Table == texts).Select(r => $"{r.Context}|{r.DisplayName}|{r.Status}").ToList();
            Assert.Equal(3, seen.Count);
            Assert.Contains("Billing reminder|Are you still there?|Equal", seen);
            Assert.Contains("Mortgage reminder|Are you still there? This chat closes in 5 minutes.|MissingInTarget", seen);
            Assert.Contains("Mortgage reminder|¿Sigue ahí? Este chat se cerrará en 5 minutos.|MissingInTarget", seen);

            var plan = session.BuildPlan(mine.Select(l => l.Ref));
            Assert.DoesNotContain(plan.Operations, o => o.Status == "blocked");
            // They come with their rule, without being ticked.
            Assert.Equal(2, plan.Operations.Count(o => o.Table == texts && o.AutoIncluded));
            var run = T.Run(session, plan, dry: false);
            Assert.Equal(0, run.Summary.Failed);
            var ws = s.Test.Where("msdyn_liveworkstream", "msdyn_name", "Mortgage chat").Single();
            var close = s.Test.Where(rules, "msdyn_name", "Mortgage close").Single();
            Assert.Equal(s.Test.Where("queue", "name", "Mortgage queue").Single().Id, close.GetLookup("msdyn_targetqueue").Id);
            var written = s.Test.Rows[links].Where(r => r.GetLookup("msdyn_liveworkstreamid")?.Id == ws.Id).ToList();
            Assert.Equal(2, written.Count);
            Assert.Contains(written, r => r.GetLookup("msdyn_automatedactionruleid").Id == close.Id);
            // The messages name the target's own rule, as text.
            var reminder = s.Test.Where(rules, "msdyn_name", "Mortgage reminder").Single();
            var msgs = s.Test.Rows[texts].Where(r => Values.Text(r.Get("msdyn_entityrecordid")) == reminder.Id.ToString()).ToList();
            Assert.Equal(new[] { 1033L, 1034L }, msgs.Select(r => Convert.ToInt64(r.Get("msdyn_languagecode"))).OrderBy(x => x));
            Assert.DoesNotContain(s.Test.Rows[texts], r => Values.Text(r.Get("msdyn_localizedtext")).Contains("deleted rule") || Values.Text(r.Get("msdyn_localizedtext")) == "Please wait.");
            Assert.Equal("Verified", run.Verification.State);
        }
    }

    public class ProfileTests
    {
        [Fact]
        public void Blocks_creating_a_profile_whose_phone_number_cannot_come_along_but_moves_an_inbound_voice_workstream()
        {
            var s = new Scenario(profiles: true);
            var session = new MigrationSession(s.Dev, s.Test);
            var diff = session.Compare();
            var refs = new[] { ("msdyn_liveworkstream", "Outbound profile"), ("msdyn_liveworkstream", "Inbound voice"), ("msdyn_ocvoicechannelsetting", "Outbound voice"), ("msdyn_ocvoicechannelsetting", "Inbound voice line") }
                .Select(x => T.Row(diff, x.Item1, x.Item2).Ref);
            var plan = session.BuildPlan(refs);
            Assert.Equal(new[] { "profileNumber" }, T.Op(plan, "msdyn_liveworkstream", "Outbound profile").Blockers.Select(b => b.Code));
            Assert.Contains("Outbound and inbound profiles", T.Op(plan, "msdyn_liveworkstream", "Outbound profile").Blockers[0].Message);
            Assert.Contains(T.Op(plan, "msdyn_ocvoicechannelsetting", "Outbound voice").Blockers, b => b.Code == "profileNumber");
            Assert.Equal("ready", T.Op(plan, "msdyn_liveworkstream", "Inbound voice").Status);
            Assert.Equal("ready", T.Op(plan, "msdyn_ocvoicechannelsetting", "Inbound voice line").Status);
        }
    }

    public class SolutionCopyTests
    {
        [Fact]
        public void Pairs_a_record_a_solution_import_brought_over_by_unique_name_updates_it_and_rolls_back()
        {
            var s = new Scenario(solutionCopies: true);
            var session = new MigrationSession(s.Dev, s.Test);
            var diff = session.Compare();

            var method = T.Row(diff, "msdyn_assignmentconfiguration", "Billing assignment");
            Assert.Equal(RecordStatus.Changed, method.Status);
            Assert.Contains(method.Fields, f => f.Name == "msdyn_queueid");
            Assert.Contains(method.Fields, f => f.Name == "msdyn_name");
            Assert.DoesNotContain(method.Fields, f => f.Name == "msdyn_uniquename");
            Assert.Equal(RecordStatus.Equal, T.Row(diff, "msdyn_assignmentconfigurationstep", "Inbound only").Status);
            Assert.Single(T.Rows(diff, "msdyn_assignmentconfiguration", "Inbound only"), r => r.Status == RecordStatus.ExtraInTarget);

            // A queue the target has under the same id, renamed since, is that queue: no second one.
            var queue = T.Row(diff, "queue", "Mortgage queue");
            Assert.Equal(RecordStatus.Changed, queue.Status);
            Assert.Equal(new[] { "name" }, queue.Fields.Select(f => f.Name));
            Assert.Empty(T.Rows(diff, "queue", "Mortgage"));

            var plan = session.BuildPlan(new[] { method.Ref });
            var op = plan.Operations.Single(o => o.Table == "msdyn_assignmentconfiguration");
            Assert.Equal("update", op.Op);
            Assert.Equal("ready", op.Status);
            Assert.Contains(op.Warnings, w => w.Contains("managed solution"));

            var run = T.Run(session, plan, dry: false);
            Assert.Equal(0, run.Summary.Failed);
            var record = s.Test.Find("msdyn_assignmentconfiguration", s.TestIds["billingMethod"]);
            Assert.Equal("Billing assignment", record.Get("msdyn_name"));
            Assert.Equal(s.TestIds["billingQueue"], record.GetLookup("msdyn_queueid").Id);
            Assert.Equal("Verified", run.Verification.State);

            var rb = session.Rollback(run.Snapshot);
            Assert.Empty(rb.Unresolved);
            record = s.Test.Find("msdyn_assignmentconfiguration", s.TestIds["billingMethod"]);
            Assert.Equal("Inbound only", record.Get("msdyn_name"));
            Assert.Null(record.GetLookup("msdyn_queueid"));
        }
    }

    public class CopyTests
    {
        [Fact]
        public void Copies_that_differ_only_in_spaces_around_a_text_are_one_record()
        {
            var s = new Scenario();
            s.Dev.Add("msdyn_cannedmessage", new Dictionary<string, object> { ["msdyn_title"] = "Benefits", ["msdyn_locale_field"] = 1033L, ["msdyn_message"] = "Register for an account.\n" });
            s.Dev.Add("msdyn_cannedmessage", new Dictionary<string, object> { ["msdyn_title"] = "Benefits", ["msdyn_locale_field"] = 1033L, ["msdyn_message"] = "Register for an account." });
            var diff = new MigrationSession(s.Dev, s.Test).Compare();
            var rows = T.Rows(diff, "msdyn_cannedmessage", "Benefits");
            Assert.Single(rows);
            Assert.Equal(RecordStatus.MissingInTarget, rows[0].Status);
            Assert.Contains("2 identical copies", rows[0].Note);
        }
    }

    public class IntakeRuleTests
    {
        readonly Scenario _s = new Scenario(recordRouting: true);
        readonly MigrationSession _session;
        readonly DiffModel _diff;
        readonly RecordDiff _mortgage;

        public IntakeRuleTests()
        {
            _session = new MigrationSession(_s.Dev, _s.Test);
            _diff = _session.Compare();
            _mortgage = T.Row(_diff, Intake.Table, "Mortgage cases");
        }

        List<string> TestRuleNames()
        {
            var hub = _s.Test.Rows["msdyn_masterentityroutingconfiguration"].Single();
            var rs = _s.Test.Find("msdyn_decisionruleset", hub.GetLookup("msdyn_rulesetid").Id);
            var doc = new System.Xml.XmlDocument();
            doc.LoadXml((string)rs.Get("msdyn_rulesetdefinition"));
            return doc.SelectNodes("//rules/rule").Cast<System.Xml.XmlElement>().Select(e => e.GetAttribute("name")).ToList();
        }

        [Fact]
        public void Compares_the_rules_one_by_one_by_name_under_their_hub()
        {
            Assert.Equal(RecordStatus.Equal, T.Row(_diff, Intake.Table, "Billing cases").Status);
            Assert.Equal(RecordStatus.MissingInTarget, _mortgage.Status);
            Assert.Equal("Case routing hub", _mortgage.Context);
            Assert.Equal(RecordStatus.ExtraInTarget, T.Row(_diff, Intake.Table, "Test cases").Status);
            Assert.Null(T.Row(_diff, "msdyn_decisionruleset", "Case decision ruleset"));
        }

        [Fact]
        public void A_rule_sits_under_the_workstream_it_routes_to_and_is_ticked_with_it()
        {
            Assert.Equal("msdyn_liveworkstream", _mortgage.DependsOn[0].Table);
            Assert.True(_mortgage.DependsOn[0].Owner);
            Assert.Contains(_mortgage.DependsOn, d => d.Table == Intake.HubTable);
            var sel = new Selection(_diff);
            sel.Toggle(T.Row(_diff, "msdyn_liveworkstream", "Mortgage chat").Ref);
            Assert.Contains(_mortgage.Ref, sel.Selected);
        }

        [Fact]
        public void Merges_the_rule_into_the_target_ruleset_checks_it_and_rolls_back()
        {
            var plan = _session.BuildPlan(new[] { _mortgage.Ref });
            var op = plan.Operations.Single(o => o.Table == Intake.Table);
            Assert.Equal("ready", op.Status);
            Assert.Equal("createdEarlier", op.Dependencies.Single(d => d.Table == "msdyn_liveworkstream").State);

            var dry = T.Run(_session, plan, dry: true);
            Assert.Equal(Outcome.WouldCreate, dry.Items.Single(i => i.Table == Intake.Table).Outcome);

            var run = T.Run(_session, plan, dry: false);
            Assert.Equal(0, run.Summary.Failed);
            Assert.Equal(Outcome.Created, run.Items.Single(i => i.Table == Intake.Table).Outcome);
            Assert.Equal(new[] { "Test cases", "Billing cases", "Mortgage cases" }, TestRuleNames());
            var hub = _s.Test.Rows["msdyn_masterentityroutingconfiguration"].Single();
            var def = (string)_s.Test.Find("msdyn_decisionruleset", hub.GetLookup("msdyn_rulesetid").Id).Get("msdyn_rulesetdefinition");
            var ws = _s.Test.Where("msdyn_liveworkstream", "msdyn_name", "Mortgage chat").Single();
            Assert.Contains(ws.Id.ToString(), def);
            Assert.DoesNotContain(_s.DevIds["mortgageChat"].ToString(), def);
            Assert.Equal("Verified", run.Verification.State);

            var rb = _session.Rollback(run.Snapshot);
            Assert.Empty(rb.Unresolved);
            Assert.Equal(new[] { "Test cases", "Billing cases" }, TestRuleNames());
        }
    }

    public class RunTests
    {
        [Fact]
        public void A_dry_run_writes_nothing_and_fails_nothing()
        {
            var s = new Scenario();
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var plan = session.BuildPlan(null);
            var run = T.Run(session, plan, dry: true);
            Assert.Empty(s.Test.Writes);
            Assert.Equal(0, run.Summary.Failed);
            Assert.Equal(0, run.Summary.Skipped);
            Assert.Equal(plan.Operations.Count(o => o.Status == "ready" && o.Op == "create"), run.Summary.Created);
            Assert.Equal(6, run.Summary.Linked);   // 3 lookups set at the end, 3 quick-reply links
        }

        [Fact]
        public void A_dry_run_after_a_compare_reads_nothing_again()
        {
            var s = new Scenario();
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            int before = s.Dev.MetadataReads + s.Dev.RecordReads + s.Test.MetadataReads + s.Test.RecordReads;
            T.Run(session, session.BuildPlan(null), dry: true);
            Assert.Equal(before, s.Dev.MetadataReads + s.Dev.RecordReads + s.Test.MetadataReads + s.Test.RecordReads);
        }

        [Fact]
        public void An_apply_re_reads_only_the_target_records()
        {
            var s = new Scenario();
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var plan = session.BuildPlan(null);
            int dev = s.Dev.MetadataReads + s.Dev.RecordReads, meta = s.Test.MetadataReads, recs = s.Test.RecordReads;
            T.Run(session, plan, dry: false);
            Assert.Equal(dev, s.Dev.MetadataReads + s.Dev.RecordReads);
            Assert.Equal(meta, s.Test.MetadataReads);
            Assert.True(s.Test.RecordReads > recs);
        }

        [Fact]
        public void An_apply_writes_every_ready_record_checks_it_and_rolls_back_exactly()
        {
            var s = new Scenario();
            var before = s.Test.Copy("https://contoso-test-before.crm4.dynamics.com");
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var snapshots = new List<Snapshot>();
            var run = T.Run(session, session.BuildPlan(null), dry: false, snapshots);

            Assert.Equal(0, run.Summary.Failed);
            Assert.Equal(0, run.Summary.Skipped);
            Assert.Equal(3, run.Summary.Blocked);
            Assert.Equal("Verified", run.Verification.State);
            Assert.Equal(run.Verification.Checked, run.Verification.Matched);
            Assert.Empty(run.Verification.Added);

            // GUIDs inside the ruleset now point at the target's records.
            var route = s.Test.Where("msdyn_decisionruleset", "msdyn_uniquename", "contoso_mortgage_route").Single();
            var queue = s.Test.Where("queue", "name", "Mortgage queue").Single();
            Assert.Contains(queue.Id.ToString(), (string)route.Get("msdyn_rulesetdefinition"));
            Assert.DoesNotContain(s.DevIds["mortgageQueue"].ToString(), (string)route.Get("msdyn_rulesetdefinition"));

            // The link to a later table was set in the final pass.
            var ws = s.Test.Where("msdyn_liveworkstream", "msdyn_name", "Mortgage chat").Single();
            // Its allowed presences (a multi-select choice) came along.
            Assert.Equal("192360000,192360001", Values.Text(ws.Get("msdyn_allowedpresences")));
            Assert.Equal(queue.Id, ws.GetLookup("msdyn_defaultqueue").Id);

            // A ruleset's second write is an update without the unique name.
            var second = s.Test.Writes.Where(w => w.Table == "msdyn_decisionruleset" && w.Method == "Update").ToList();
            Assert.Single(second);
            Assert.False(second[0].Values.ContainsKey("msdyn_uniquename"));

            // The quick reply is on both workstreams and carries its tag.
            Assert.Equal(2, s.Test.Rows["msdyn_msdyn_cannedmessage_liveworkstream"].Count);
            Assert.Single(s.Test.Rows["msdyn_msdyn_cannedmessage_msdyn_octag"]);

            // Only the blocked records are left to move.
            var again = new MigrationSession(s.Dev, s.Test);
            again.Compare();
            Assert.Equal(new[] { "ChatGPT notification", "GPT chat", "Mortgage WhatsApp" }, again.BuildPlan(null).Operations.Where(o => o.Op != "skip-existing").Select(o => o.DisplayName).OrderBy(x => x));

            var rb = session.Rollback(run.Snapshot);
            Assert.Empty(rb.Unresolved);
            Assert.Equal(run.Summary.Created, rb.Deleted);
            var diff = new MigrationSession(before, s.Test).Compare();
            Assert.Equal(0, diff.Summary.MissingInTarget + diff.Summary.ExtraInTarget + diff.Summary.Changed);
        }

        [Fact]
        public void The_check_afterwards_lists_what_dataverse_added_and_rollback_removes_it()
        {
            var s = new Scenario(provisionRoutingContract: true);
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var run = T.Run(session, session.BuildPlan(null), dry: false);
            Assert.Contains(run.Verification.Added, a => a.Table == "msdyn_decisioncontract");
            Assert.Contains(run.Snapshot.Created, c => c.Label.StartsWith("Routing contract Dataverse created", StringComparison.Ordinal));
            var contracts = s.Test.Rows["msdyn_decisioncontract"].Count;
            var rb = session.Rollback(run.Snapshot);
            Assert.Empty(rb.Unresolved);
            Assert.True(s.Test.Rows["msdyn_decisioncontract"].Count < contracts);
        }

        [Fact]
        public void The_check_afterwards_reports_a_write_that_dataverse_changed()
        {
            var s = new Scenario();
            s.Test.OnWrite = (method, table, r) => { if (table == "queue" && method == "Create") r.Values["msdyn_priority"] = 99L; };
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var v = T.Run(session, session.BuildPlan(null), dry: false).Verification;
            Assert.Equal("Differences", v.State);
            var d = Assert.Single(v.Differences);
            Assert.Equal("Mortgage queue", d.DisplayName);
            Assert.Equal("Priority", d.Fields[0].Label);
            Assert.Equal("2|99", $"{d.Fields[0].Source}|{d.Fields[0].Target}");
        }

        [Fact]
        public void A_failed_write_holds_back_only_what_depends_on_it()
        {
            var s = new Scenario();
            s.Test.FailWhen = (method, table, values) => table == "queue" && method == "Create" ? "A queue with this name already exists." : null;
            var session = new MigrationSession(s.Dev, s.Test);
            session.Compare();
            var run = T.Run(session, session.BuildPlan(null), dry: false);
            var failed = Assert.Single(run.Items, i => i.Outcome == Outcome.Failed);
            Assert.Equal("Mortgage queue", failed.DisplayName);
            Assert.Equal("A queue with this name already exists.", failed.Message);
            Assert.Equal(Outcome.Skipped, run.Items.Single(i => i.DisplayName == "Mortgage route").Outcome);
            Assert.Equal(Outcome.Created, run.Items.Single(i => i.Table == "msdyn_cannedmessage" && i.DisplayName == "Greeting").Outcome);
            var d = Assert.Single(run.Verification.Differences);
            Assert.Equal("Mortgage chat", d.DisplayName);
        }
    }
}
