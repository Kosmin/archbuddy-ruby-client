# frozen_string_literal: true

module Archbuddy
  module Collect
    # THE single trust boundary (K-5). Converts neutral Raw* value objects (real
    # symbol space) into:
    #
    #   (a) the OPAQUE graph hash — zero app semantics: opaque node ids, the
    #       contract kind set, class_id refs (cls_ ids that appear ONLY here as
    #       references, never as their own nodes[] entry — D42), all timing
    #       fields null (static capture — D4).
    #
    #   (b) the SECRET id-map hash — { "ids" => { opaque_id => {file,line,symbol,
    #       kind,class_id} } } including kind:"class_rollup" entries for every
    #       cls_ class id so the reporter can de-anonymize class rollups.
    #
    # This is the ONLY collector code that mints ids, and it mints them solely
    # via ArchitectureAuditor::Contract::Ids (D25/D41 — never reimplemented).
    class Anonymizer
      Ids       = ArchitectureAuditor::Contract::Ids
      Validator = ArchitectureAuditor::Contract::Validator

      Result = Struct.new(:graph, :id_map, keyword_init: true)

      # v0.10 W1-A1 emission gate probe: a minimal, otherwise-valid graph whose
      # single node carries `entrypoint_kind`. VERIFIED against the live engine
      # (v0.6, graph 1.2): the node schema sets additionalProperties:false
      # (graph.v1.schema.json:44) and Emitter runs Validator.validate! before
      # writing — so an undeclared `entrypoint_kind` key would FAIL D37
      # validation, NOT be ignored. Until the engine declares the OPTIONAL
      # field (W6/graph 1.3), the category is held CLIENT-SIDE (RawNode +
      # id-map descriptor); this probe makes the graph.yml passthrough light
      # up automatically once the installed engine schema accepts the key.
      ENTRYPOINT_KIND_PROBE_GRAPH = {
        "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
        "generator"      => {
          "tool" => "archbuddy-probe", "adapter" => "ruby", "capture" => "static"
        },
        "nodes"       => [{
          "id"              => "n_000000000000",
          "kind"            => "function",
          "class_id"        => nil,
          "loc"             => nil,
          "self_time_ms"    => nil,
          "total_time_ms"   => nil,
          "count"           => nil,
          "entrypoint_kind" => "controllers"
        }],
        "edges"       => [],
        "entrypoints" => []
      }.freeze

      # True when the installed engine's graph schema accepts an
      # `entrypoint_kind` node property (memoized once per process).
      def self.graph_schema_accepts_entrypoint_kind?
        return @graph_schema_accepts_entrypoint_kind unless @graph_schema_accepts_entrypoint_kind.nil?

        @graph_schema_accepts_entrypoint_kind =
          Validator.valid?(:graph, ENTRYPOINT_KIND_PROBE_GRAPH)
      end

      # v0.10 W2-C (CR-5) emission gate probe — the terminal_kind twin of
      # ENTRYPOINT_KIND_PROBE_GRAPH. Same verified reality: the 1.2 engine
      # node schema is additionalProperties:false, so an undeclared
      # `terminal_kind` key FAILS validation (it is NOT ignored). Until the
      # engine declares the OPTIONAL field (W5/graph 1.3) the egress category
      # is held CLIENT-SIDE (RawNode + id-map descriptor); this probe lights
      # the graph.yml passthrough up automatically once the installed engine
      # schema accepts the key.
      TERMINAL_KIND_PROBE_GRAPH = {
        "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
        "generator"      => {
          "tool" => "archbuddy-probe", "adapter" => "ruby", "capture" => "static"
        },
        "nodes"       => [{
          "id"            => "ext_000000000000",
          "kind"          => "external",
          "class_id"      => nil,
          "loc"           => nil,
          "self_time_ms"  => nil,
          "total_time_ms" => nil,
          "count"         => nil,
          "terminal_kind" => "http"
        }],
        "edges"       => [],
        "entrypoints" => []
      }.freeze

      # True when the installed engine's graph schema accepts a
      # `terminal_kind` node property (memoized once per process).
      # Probe: does the INSTALLED engine graph schema declare `unresolved_calls`?
      # Memoized once per process, same shape as the two probes below.
      # graph 1.9: the per-node `flow` expression. Same declared-key probe as
      # unresolved_calls below — an older engine schema rejects unknown node keys.
      def self.graph_schema_accepts_flow?
        return @graph_schema_accepts_flow unless @graph_schema_accepts_flow.nil?

        @graph_schema_accepts_flow =
          begin
            schema = JSON.parse(File.read(ArchitectureAuditor::Contract::Validator.schema_path(:graph)))
            schema.dig("definitions", "node", "properties").key?("flow")
          rescue StandardError
            false
          end
      end

      # The top-level `classes` section (graph 1.10): read from the installed
      # engine's schema, like `flow`, so an older engine gets a graph it accepts.
      def self.graph_schema_accepts_classes?
        return @graph_schema_accepts_classes unless @graph_schema_accepts_classes.nil?

        @graph_schema_accepts_classes =
          begin
            schema = JSON.parse(File.read(ArchitectureAuditor::Contract::Validator.schema_path(:graph)))
            schema.fetch("properties").key?("classes")
          rescue StandardError
            false
          end
      end

      def self.graph_schema_accepts_unresolved_calls?
        return @graph_schema_accepts_unresolved_calls unless @graph_schema_accepts_unresolved_calls.nil?

        @graph_schema_accepts_unresolved_calls =
          begin
            schema = JSON.parse(File.read(ArchitectureAuditor::Contract::Validator.schema_path(:graph)))
            schema.dig("definitions", "node", "properties").key?("unresolved_calls")
          rescue StandardError
            false
          end
      end

      def self.graph_schema_accepts_terminal_kind?
        return @graph_schema_accepts_terminal_kind unless @graph_schema_accepts_terminal_kind.nil?

        @graph_schema_accepts_terminal_kind =
          Validator.valid?(:graph, TERMINAL_KIND_PROBE_GRAPH)
      end

      # v0.12 CL-C (L19) emission gate probe — the outcome_arity clone of
      # ENTRYPOINT_KIND_PROBE_GRAPH. Same verified reality: a graph-1.3
      # engine's node schema is additionalProperties:false, so an undeclared
      # `outcome_arity` key FAILS validation (it is NOT ignored). Until the
      # engine declares the OPTIONAL graph-1.4 field, the arity is held
      # CLIENT-SIDE (RawNode + id-map descriptor); the graph.yml passthrough
      # lights up automatically once the installed engine schema accepts it.
      OUTCOME_ARITY_PROBE_GRAPH = {
        "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
        "generator"      => {
          "tool" => "archbuddy-probe", "adapter" => "ruby", "capture" => "static"
        },
        "nodes"       => [{
          "id"            => "n_000000000000",
          "kind"          => "function",
          "class_id"      => nil,
          "loc"           => nil,
          "self_time_ms"  => nil,
          "total_time_ms" => nil,
          "count"         => nil,
          "outcome_arity" => 2
        }],
        "edges"       => [],
        "entrypoints" => []
      }.freeze

      # True when the installed engine's graph schema accepts an
      # `outcome_arity` node property (memoized once per process).
      def self.graph_schema_accepts_outcome_arity?
        return @graph_schema_accepts_outcome_arity unless @graph_schema_accepts_outcome_arity.nil?

        @graph_schema_accepts_outcome_arity =
          Validator.valid?(:graph, OUTCOME_ARITY_PROBE_GRAPH)
      end

      # v0.12 CL-C (L19) emission gate probe — the escapes twin. Emitted onto
      # graph nodes only when TRUE (absent = false), so an escape-free repo's
      # graph stays byte-identical under either engine posture.
      ESCAPES_PROBE_GRAPH = {
        "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
        "generator"      => {
          "tool" => "archbuddy-probe", "adapter" => "ruby", "capture" => "static"
        },
        "nodes"       => [{
          "id"            => "n_000000000000",
          "kind"          => "function",
          "class_id"      => nil,
          "loc"           => nil,
          "self_time_ms"  => nil,
          "total_time_ms" => nil,
          "count"         => nil,
          "escapes"       => true
        }],
        "edges"       => [],
        "entrypoints" => []
      }.freeze

      # True when the installed engine's graph schema accepts an `escapes`
      # node property (memoized once per process).
      def self.graph_schema_accepts_escapes?
        return @graph_schema_accepts_escapes unless @graph_schema_accepts_escapes.nil?

        @graph_schema_accepts_escapes =
          Validator.valid?(:graph, ESCAPES_PROBE_GRAPH)
      end

      # v0.13-usage (C5) emission gate probe — the EDGE twin of the four NODE
      # probes above. VERIFIED against a live 1.6 engine: the graph EDGE schema
      # is additionalProperties:false exactly as the node schema is, so an
      # undeclared `usage` key FAILS validation rather than being ignored —
      # reproduced verbatim:
      #   "The property '#/edges/0' contains additional properties [\"usage\"]"
      #
      # WHY A PROBE, when cco_role deliberately has none (see the note on the
      # role emission below): that argument rests on graph 1.5 being INSIDE
      # EnginePreflight's engine >= 0.12 floor. `usage` is graph 1.7 and 0.12
      # ships 1.6, so a floor-satisfying, gemspec-satisfying engine
      # (">= 0.12, < 1.0") REJECTS the key. The failing configuration is live,
      # not theoretical, and Emitter validates BEFORE writing — so without this
      # gate every collect against such an engine would RAISE instead of
      # degrading.
      #
      # `nodes: []` with edge ids no node declares is deliberate: the graph
      # schema carries no referential integrity (shape only), and the four node
      # probes use the mirror trick (`edges: []`). Confirmed by running this
      # probe MINUS the usage key, which validates under BOTH postures — so a
      # false answer is attributable to `usage` alone and never to a malformed
      # probe. That baseline is spec-locked, which is one guard the four
      # existing probes do not have.
      USAGE_PROBE_GRAPH = {
        "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
        "generator"      => {
          "tool" => "archbuddy-probe", "adapter" => "ruby", "capture" => "static"
        },
        "nodes"       => [],
        "edges"       => [{
          "from"         => "n_000000000000",
          "to"           => "n_000000000001",
          "calls"        => 1,
          "count"        => nil,
          "self_time_ms" => nil,
          "usage"        => { "value" => 1 }
        }],
        "entrypoints" => []
      }.freeze

      # True when the installed engine's graph schema accepts an edge `usage`
      # property (memoized once per process).
      def self.graph_schema_accepts_usage?
        return @graph_schema_accepts_usage unless @graph_schema_accepts_usage.nil?

        @graph_schema_accepts_usage = Validator.valid?(:graph, USAGE_PROBE_GRAPH)
      end

      # An edge resting on a receiver type that did not come from source is
      # labelled with graph 1.11's edge `provenance` members. Gated the same
      # way as `usage`: an older engine rejects the value, so it is emitted
      # only when accepted. (`manual`, the whole edge asserted, is the
      # ManualOverlay's and is never written here.)
      TYPE_PROVENANCE = { observed: "observed_type", asserted: "asserted_type" }.freeze

      TYPE_PROVENANCE_PROBE_GRAPH = USAGE_PROBE_GRAPH.merge(
        "edges" => [USAGE_PROBE_GRAPH["edges"].first.reject { |k, _| k == "usage" }
                                                     .merge("provenance" => "observed_type")]
      ).freeze

      def self.graph_schema_accepts_type_provenance?
        return @graph_schema_accepts_type_provenance unless @graph_schema_accepts_type_provenance.nil?

        @graph_schema_accepts_type_provenance = Validator.valid?(:graph, TYPE_PROVENANCE_PROBE_GRAPH)
      end

      def initialize(adapter_result, tool:, adapter:)
        @adapter_result = adapter_result
        @tool           = tool
        @adapter        = adapter
      end

      def call
        @id_for_key   = {}   # RawNode#real_key => opaque node/ext id
        @class_ids    = {}   # class real key   => cls_ id
        @id_map_ids   = {}   # opaque id        => secret descriptor
        graph_nodes   = []
        flows         = [] # [node_hash, wire flow with real keys], finished once every id exists

        @adapter_result.nodes.each do |raw|
          node_id  = mint_node_id(raw)
          class_id = raw.class_rollup? ? class_id_for(raw) : nil

          # FIRST-DEF-WINS (v0.8): dropping `line` from identity means two raws with
          # the same (rel_file, symbol) now share a real_key and mint the SAME id.
          # The SymbolTable already collapses same-fq source defs upstream, but we
          # guard here too: the first def owns the id + its id-map (line) payload;
          # a later same-key raw is NOT emitted as a duplicate graph node and does
          # NOT overwrite the payload. This is a deterministic collapse, NOT a
          # fabricated merge of two distinct methods.
          if @id_for_key.key?(raw.real_key)
            next
          end

          @id_for_key[raw.real_key] = node_id

          node_hash = {
            "id"            => node_id,
            "kind"          => raw.kind,
            "class_id"      => class_id,
            # D7/D16/D18: graph.yml carries ZERO app semantics. The real
            # rel_file:line lives ONLY in the secret id-map (below, as
            # file/line). The opaque node's loc is therefore always null
            # (the schema types loc as ["string","null"]). Emitting the real
            # path here would leak app file paths into the shareable graph.
            "loc"           => nil,
            "self_time_ms"  => nil,
            "total_time_ms" => nil,
            "count"         => nil,
            # Opaque path-cost integers (graph schema 1.1, P3+P9). These carry NO
            # app semantics — just two counts — so they belong in the shareable
            # graph node, NOT the secret id-map. branches=Π(arm-count) (≥1),
            # decisions=raw decision-point count (≥0).
            "branches"      => raw.branches,
            "decisions"     => raw.decisions
          }

          # L3 (v0.6): the client no longer emits the `sink_open` proxy. A db_op
          # is a plain COST-1 terminal; the engine no longer consumes the field
          # and keeps it DECLARED-but-optional in the graph schema (graph stays
          # 1.2 — absent `sink_open` validates).

          # v0.10 W1-A1: emit the ingress category onto the shareable graph node
          # ONLY when non-nil AND the installed engine schema declares the field
          # (see ENTRYPOINT_KIND_PROBE_GRAPH — a 1.2 engine REJECTS unknown node
          # keys, it does not ignore them). The category is a non-secret string
          # (no app symbols), so it is safe on both surfaces.
          if raw.entrypoint_kind && self.class.graph_schema_accepts_entrypoint_kind?
            node_hash["entrypoint_kind"] = raw.entrypoint_kind
          end

          # v0.10 W2-C (CR-5): the egress category on category-bearing external
          # sinks — same gate discipline as entrypoint_kind above (a 1.2 engine
          # REJECTS unknown node keys). A fixed-vocab word (http|gem|queue),
          # never a real symbol — SECRET-safe on the opaque graph (I8).
          if raw.terminal_kind && self.class.graph_schema_accepts_terminal_kind?
            node_hash["terminal_kind"] = raw.terminal_kind
          end

          # v0.13-locality: how many call sites in this node's body the collector
          # could not resolve. Emitted ONLY when non-zero AND the installed engine
          # schema declares the field (same gate discipline as the two above — a
          # 1.5 engine REJECTS unknown node keys, it does not ignore them). A bare
          # integer, no app semantics, so it is SECRET-safe on the opaque graph.
          if raw.unresolved_calls.to_i.positive? && self.class.graph_schema_accepts_unresolved_calls?
            node_hash["unresolved_calls"] = raw.unresolved_calls
          end

          # v0.12 CL-C (L16/L17/L19): outcome_arity rides the shareable graph
          # node ONLY when resolved (non-nil — never fabricated) AND the
          # installed engine schema declares the graph-1.4 field. A plain
          # small integer (1..5) — zero app semantics. Sinks are never
          # stamped upstream, so they can never carry the key here.
          if raw.outcome_arity && self.class.graph_schema_accepts_outcome_arity?
            node_hash["outcome_arity"] = raw.outcome_arity
          end

          # v0.12 CL-C (L18/L19): escapes rides ONLY when TRUE (absent =
          # false — an escape-free repo's graph is byte-identical to v0.10)
          # AND the engine schema declares it. A bare boolean — SECRET-safe.
          if raw.escapes && self.class.graph_schema_accepts_escapes?
            node_hash["escapes"] = true
          end

          # configurator W3 (C6/C7): the INERT crossing-role tag, emitted ONLY
          # when the profile actually declared one for this node — nil stays
          # ABSENT (undeclared), never "unknown" and never a default.
          #
          # NO SCHEMA PROBE, deliberately unlike the four gates above (C-13).
          # Those shipped while the engine floor still admitted a build whose
          # node schema rejected the key; from W2 on the client REFUSES to run
          # below engine 0.12 (Collect::EnginePreflight), and graph 1.5 — the
          # revision that declares `cco_role` — is inside that floor. One
          # precondition, checked once and loudly, beats a per-emission probe
          # that can only re-answer a question the preflight already settled.
          #
          # The property NAME is read from its ONE producer (L12) so a rename in
          # the contract can never leave the client emitting a stale key.
          if raw.cco_role
            node_hash[ArchitectureAuditor::Contract::NODE_ROLE_KEY] = raw.cco_role
          end

          flows << [node_hash, raw.flow] if raw.flow && self.class.graph_schema_accepts_flow?
          graph_nodes << node_hash

          @id_map_ids[node_id] = {
            "file"            => raw.rel_file,
            "line"            => raw.line,
            "symbol"          => raw.symbol,
            "kind"            => raw.kind,
            "class_id"        => class_id,
            # v0.10 W1-A1: ingress category (nil for non-entrypoints and for
            # category-unknown entrypoints) — read back by the aggregate
            # writer (W3) via the Deanonymizer descriptor.
            "entrypoint_kind" => raw.entrypoint_kind,
            # v0.10 W2-C (CR-5): egress category (http|gem|queue) — non-nil
            # ONLY on category-bearing external sinks; the generic <external>
            # sink and every non-sink node carry nil.
            "terminal_kind"   => raw.terminal_kind,
            # v0.12 CL-C: arity/escape facts mirrored UNCONDITIONALLY (the
            # id-map is client-owned — no schema gate needed; the
            # entrypoint_kind precedent). outcome_arity int|nil (nil =
            # unresolved/sink — never fabricated); escapes bool. Read back by
            # the counter wave's v4 fragment fold (A5).
            "outcome_arity"   => raw.outcome_arity,
            "escapes"         => raw.escapes
          }
        end

        # A flow names callees by real key; the shareable graph names them by id.
        # The same opaque ids the edges carry, so the flow adds no app semantics.
        flows.each { |node_hash, flow| node_hash["flow"] = flow_with_ids(flow) }

        graph = {
          "schema_version" => ArchitectureAuditor::Contract::SCHEMA_VERSION,
          "generator"      => {
            "tool"    => @tool,
            "adapter" => @adapter,
            "capture" => "static"
          },
          "nodes"       => graph_nodes,
          "edges"       => build_edges,
          "entrypoints" => build_entrypoints
        }
        classes = build_classes
        graph["classes"] = classes if classes.any? && self.class.graph_schema_accepts_classes?

        Result.new(graph: graph, id_map: { "ids" => @id_map_ids })
      end

      private

      def mint_node_id(raw)
        # The external sink has no real file/line; mint it as an ext_ id keyed by
        # its synthetic symbol so it is stable and matches the D41 regex.
        # v0.8: identity is (rel_file, symbol) — NO line. `line` stays in the
        # id-map DISPLAY payload only (below), never in the minted id.
        case raw.kind
        when "external"
          Ids.external_id(raw.rel_file.to_s, raw.symbol)
        else
          Ids.node_id(raw.rel_file.to_s, raw.symbol)
        end
      end

      # Mint the cls_ rollup id for a node's owning class and record it in the
      # id-map (with kind:"class_rollup"). Returns the cls_ id; it is referenced
      # by nodes via class_id but NEVER added to graph nodes[] (D42).
      def class_id_for(raw)
        class_id_of(raw.class_rel_file, raw.class_line, raw.class_symbol)
      end

      def class_id_of(rel_file, line, symbol)
        # v0.8: class identity is (class_rel_file, class_symbol) — NO class_line.
        # The dedup key mirrors the engine canonical key (NUL-joined, line-free).
        key = "#{rel_file}\x00#{symbol}"
        @class_ids[key] ||= begin
          cls_id = Ids.class_id(rel_file.to_s, symbol)
          @id_map_ids[cls_id] = {
            "file"     => rel_file,
            "line"     => line,
            "symbol"   => symbol,
            "kind"     => "class_rollup",
            "class_id" => nil
          }
          cls_id
        end
      end

      # One row per class group, in opaque ids: the class, its parent class (or
      # nil) and the node ids of its own and inherited members. Members are
      # ids the nodes already carry, so the section adds no app semantics
      # beyond which nodes run together.
      def build_classes
        groups = @adapter_result.respond_to?(:class_groups) ? @adapter_result.class_groups : nil
        (groups || []).filter_map do |g|
          own = g.own.filter_map { |k| @id_for_key[k] }.uniq
          inherited = g.inherited.filter_map { |k| @id_for_key[k] }.uniq - own
          next if own.empty? && inherited.empty?

          {
            "id"        => class_id_of(g.class_rel_file, g.class_line, g.class_symbol),
            "parent"    => g.parent_symbol && class_id_of(g.parent_rel_file, g.parent_line, g.parent_symbol),
            "own"       => own,
            "inherited" => inherited
          }
        end
      end

      # A slot whose callee has no id (never expected: every edge target is a
      # node) falls back to 1 rather than naming a real symbol.
      def flow_with_ids(x)
        return x unless x.is_a?(Array) && x.first.is_a?(String)
        return x if x.first == "k"

        if x.first == "call"
          id = @id_for_key[x[1]]
          return id ? ["call", id] : ["k", 1, 0, 0]
        end
        [x.first, *x.drop(1).map { |a| flow_with_ids(a) }]
      end

      def build_edges
        @adapter_result.edges.filter_map do |edge|
          from = @id_for_key[edge.from_key]
          to   = @id_for_key[edge.to_key]
          next if from.nil? || to.nil?

          hash = {
            "from"         => from,
            "to"           => to,
            "calls"        => edge.calls,
            "count"        => nil,
            "self_time_ms" => nil
          }

          # v0.13-usage (C6): the per-edge call-site usage histogram rides the
          # shareable graph ONLY when the edge actually observed a classified
          # call site AND the installed engine schema declares the graph-1.7
          # field (see USAGE_PROBE_GRAPH — a 1.6 engine REJECTS unknown EDGE
          # keys exactly as it rejects unknown node keys). Sparse by
          # construction: a class with zero observed sites is omitted, and an
          # edge with nothing classified omits the key ENTIRELY rather than
          # emitting an empty object — absent over fabricated. Four small
          # integers, no app semantics: SECRET-safe.
          #
          # No sorting here: Contract::Serializer#deep_sort sorts keys at every
          # nesting level on write, so the sub-hash renders alphabetically
          # regardless of insertion order.
          if edge.usage && !edge.usage.empty? && self.class.graph_schema_accepts_usage?
            hash["usage"] = edge.usage.transform_keys(&:to_s)
          end
          if edge.respond_to?(:evidence) && edge.evidence && self.class.graph_schema_accepts_type_provenance?
            hash["provenance"] = TYPE_PROVENANCE.fetch(edge.evidence)
          end

          hash
        end
      end

      def build_entrypoints
        @adapter_result.entrypoints.filter_map do |ep|
          @id_for_key[ep.node_key]
        end.uniq
      end
    end
  end
end
