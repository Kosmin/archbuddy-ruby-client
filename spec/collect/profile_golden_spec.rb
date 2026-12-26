# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "support/golden_corpus"

# THE PURITY GATE (configurator W2).
#
# The profile migration moved the collector's ecosystem vocabulary out of
# hardcoded Ruby constants and into the engine-shipped `ruby.rails` profile
# document. That is a DATA MOVE, so its correctness criterion is total: the
# emitted bytes must not change.
#
# These goldens were generated from PRE-migration code and committed. They are
# NOT env-gated — an env-gated golden rots, and the whole point of this gate is
# that it runs on every suite run.
#
# Discriminating power (verified by mutation): removing a single ORM verb from
# the profile, or folding the `Aws::` egress prefix into the exact-root list,
# changes these bytes.
#
# RE-BASELINED ONCE, BY configurator W3. The inert `cco_role` tag adds a KEY to
# db_op and per-target egress nodes, so the graph goldens were regenerated. The
# whole delta was 24 added lines, every one of them a `cco_role:` key, with ZERO
# removed lines and all five id-map goldens plus the cron ledger byte-untouched
# — i.e. no node, edge or entrypoint moved. That was a one-time observation;
# what makes it a STANDING claim is spec/collect/cco_role_inertness_spec.rb,
# which re-derives "the only delta is the cco_role key" on every run by
# capturing each corpus twice, through the shipped profile and through the same
# profile with its roles stripped.
#
# RE-BASELINED A SECOND TIME, BY the call-site-usage arc. The graph contract
# gained an OPTIONAL edge field (`usage`, graph schema 1.6 -> 1.7) and the
# collector now emits it, so the five *.graph.yml goldens legitimately moved.
# The delta is mechanically constrained and was asserted before committing:
# five changed `schema_version` lines, 57 added `usage:` blocks (one per edge,
# on EVERY edge: sample 7, jobs 7, rails 19, egress 16, roots 8) plus their 58
# class-count lines, ZERO other removals, and node / edge / entrypoint counts
# identical. All five id-map goldens and the cron ledger are byte-untouched.
# NEITHER documented regeneration trigger applied — no corpus changed and this
# is not the profile migration — so the re-baseline is deliberate, not drift.
#
# RE-BASELINED A THIRD TIME, BY the arm-aware flow (graph schema 1.8 -> 1.9).
# Every method node now carries an OPTIONAL `flow`: its use-case structure with
# each call left as a slot naming the callee's opaque id. Audited before
# committing: five changed `schema_version` lines, 44 added `flow:` blocks (one
# per method node), ZERO other removed lines, and all five id-map goldens plus
# the cron ledger byte-untouched — no node, edge or entrypoint moved.
#
# RE-BASELINED A FOURTH TIME, BY class groups (graph schema 1.9 -> 1.10). Each
# graph gains an OPTIONAL top-level `classes` section: per class, its parent
# and the ids of the nodes it runs, own and inherited. Audited before
# committing: five changed `schema_version` lines, the added `classes` blocks,
# ZERO other removed lines; one id-map gains a class_rollup entry (BaseJob, a
# parent with no methods of its own, named only as a `parent`). No node, edge
# or entrypoint moved.
#
# RE-BASELINED A FIFTH TIME, BY relation chains (OrmChain): `Widget.where(...)`
# is now typed as a relation of Widget, so `.pluck(:id)` on it is the
# `Widget.pluck` database operation instead of an unknown boundary. Audited
# before committing: that one edge moved, its unknown boundary node and its
# id-map entry are gone, nothing else changed.
#
# RE-BASELINED A SIXTH TIME, BY recorded types (graph schema 1.10 -> 1.11). The
# edge `provenance` enum gains `observed_type` and `asserted_type`, set only on
# an edge that rests on a recorded type; the corpora record none. Audited
# before committing: five changed `schema_version` lines and nothing else.
RSpec.describe "profile migration golden" do
  Archbuddy::GoldenCorpus.corpora.each_key do |corpus|
    describe "corpus #{corpus.inspect}" do
      let(:captured) { Archbuddy::GoldenCorpus.capture(corpus) }

      it "emits bytes identical to the committed pre-migration golden" do
        captured.each do |artifact, bytes|
          path = Archbuddy::GoldenCorpus.golden_path(corpus, artifact)

          expect(File.file?(path)).to be(true),
                                      "missing committed golden #{path} — regenerate deliberately, never on drift"
          expect(bytes).to eq(File.read(path)),
                           "#{corpus}.#{artifact} drifted from the committed golden"
        end
      end
    end
  end

  # The gate-passes / population-empties cell. TWO distinct empties, and the
  # shipped collector treats them differently — deliberately:
  #
  #   no Ruby sources at all -> FileEnumerator raises NoSourceError (LOUD; the
  #     CLI catches it and exits 1). "I found nothing to read" must never be
  #     reported as "I read everything and it was empty".
  #   Ruby sources that define nothing -> a clean, empty capture.
  it "refuses a root with no Ruby sources rather than reporting an empty capture" do
    Dir.mktmpdir("archbuddy-golden-empty") do |dir|
      File.write(File.join(dir, "README.md"), "no ruby here\n")

      config = Archbuddy::Collect::Config.new(language: "ruby")

      expect { Archbuddy::Collect::Registry.for("ruby").new(dir, config).collect }
        .to raise_error(Archbuddy::Collect::Adapters::Ruby::FileEnumerator::NoSourceError)
    end
  end

  # INVERTED (v0.13-locality). The old floor was ONE, because `add_external_sinks`
  # minted the generic sink UNCONDITIONALLY — a node emitted whether or not
  # anything was unresolved. That node is gone: a boundary is minted only by an
  # actual unresolved call. A file with no definitions and no calls therefore
  # yields NOTHING, and zero is now the honest floor. The change is the point —
  # the old floor was a fabricated node, not a finding.
  it "collects a definition-free root to NOTHING — no sink, no nodes, no edges, no entrypoints" do
    Dir.mktmpdir("archbuddy-golden-bare") do |dir|
      File.write(File.join(dir, "bare.rb"), "# no definitions here\n")

      config = Archbuddy::Collect::Config.new(language: "ruby")
      result = nil

      expect { result = Archbuddy::Collect::Registry.for("ruby").new(dir, config).collect }
        .not_to raise_error

      expect(result.nodes.count { |n| n.kind.to_s == "function" }).to eq(0)
      expect(result.nodes.count { |n| n.kind.to_s == "external" }).to eq(0)
      expect(result.edges).to be_empty
      expect(result.entrypoints).to be_empty
    end
  end
end
