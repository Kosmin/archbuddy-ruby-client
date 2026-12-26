# frozen_string_literal: true

module Archbuddy
  module Collect
    # Neutral, language-agnostic value objects produced by an Adapter.
    #
    # These live entirely in REAL-symbol space: they carry file paths, line
    # numbers, and fully-qualified symbol names. They are the *input* to the
    # Anonymizer and are NEVER serialized into graph.yml. The Anonymizer is the
    # single trust boundary that converts Raw* into opaque ids.
    #
    # `kind` uses the contract's node-kind vocabulary: "function", "endpoint",
    # "db_op", "external".
    module Raw
      # A definition site (method / endpoint / db_op / external sink) in real
      # symbol space.
      #
      # - rel_file:  repo-relative path (e.g. "app/models/user.rb"); nil for the
      #              synthetic external sink.
      # - line:      1-based start line; nil for the external sink. DISPLAY-ONLY
      #              (v0.8): `line` is NOT part of identity — it is carried into the
      #              id-map payload for de-anonymization/display, but a node's id
      #              (and its `real_key`) is keyed on (rel_file, symbol) only, so
      #              moving a def within a file does NOT change its id.
      # - symbol:    fully-qualified symbol, e.g. "User#save" / "User.find".
      # - kind:      contract node kind.
      # - class_rel_file / class_line / class_symbol: the owning class's def site,
      #              used to mint the cls_ class rollup id (id-map only, D42).
      #              All nil when the node has no owning app class.
      # - branches:  b(n) = Π(arm-count), the multiplicative path factor the cost
      #              model consumes (P3+P9). Defaults to 1 so non-method sinks
      #              (db_op / external) contribute a single path.
      # - decisions: d(n) = raw decision-point count. Defaults to 0.
      # - entrypoint_kind: v0.10 (A1) OPTIONAL ingress category string for
      #              detected entrypoints — one of controllers|grape|routed|
      #              top_level|pattern|jobs|rake|middleware|script (plural
      #              vocab, Reconciliation 2). nil for non-entrypoints and for
      #              entrypoints with no category evidence (never guessed).
      # - terminal_kind: v0.10 (C, CR-5) OPTIONAL egress category string for
      #              category-bearing external sinks — one of http|gem|queue
      #              (the sink-side twin of entrypoint_kind; NOT a 5th node
      #              kind). nil everywhere else, INCLUDING the generic
      #              `<external>` sink (absent → uncategorized).
      # - outcome_arity: v0.12 (L16/L17) OPTIONAL caller-visible outcome
      #              arity (Integer 1..5) from the ArityResolver. nil =
      #              unresolved (in-tree) — the field stays ABSENT downstream,
      #              never guessed. db_op/external SINKS are NEVER stamped
      #              (arity-1 terminals; the ENGINE reads absent-on-external
      #              as lenient a=1 — the L17 kind split).
      # - cco_role:  configurator W3 (C6/C7) OPTIONAL INERT crossing-role tag —
      #              one of action|configuration|no_io, read from the ENGINE
      #              profile's `role` field (ORM verb table / egress verb
      #              table). nil = UNDECLARED (the profile carries no role for
      #              this verb, or an egress sink's merged call sites disagree)
      #              and the key stays ABSENT downstream — never defaulted,
      #              never mapped onto a value. NOTHING reads it: it is emitted
      #              and carried, and no scoring or ranking path on either side
      #              of the contract consumes it (asserted by the engine's
      #              back-door lock and the client's inertness gate).
      # - escapes:   v0.12 (L18, default false) callee-definition escape flag
      #              from the EscapeScanner (yield / used-&blk / block_given?
      #              / callable-param.call / dynamic meta-send). Emitted on
      #              the graph only when TRUE (absent = false).
      # - flow:      the body's PathCount expression in wire form, each call slot
      #              naming its callee's real_key: ["call", key]. nil for nodes
      #              with no parsed body (sinks, generated methods).
      RawNode = Struct.new(
        :rel_file, :line, :symbol, :kind,
        :class_rel_file, :class_line, :class_symbol,
        :branches, :decisions, :entrypoint_kind, :terminal_kind,
        :outcome_arity, :escapes, :cco_role, :unresolved_calls, :flow,
        keyword_init: true
      ) do
        def initialize(*)
          super
          self.branches  ||= 1
          self.decisions ||= 0
          self.escapes   = false if escapes.nil?
          self.unresolved_calls ||= 0
        end

        def class_rollup?
          !class_symbol.nil?
        end

        # A stable identity key for this node in REAL space, so edges can refer
        # to endpoints before ids are minted and the Anonymizer can dedupe.
        #
        # v0.8: keyed on (rel_file, symbol) ONLY, NUL-joined — it MUST match the
        # engine's canonical key `SHA256("rel_file\x00fq_symbol")` byte-for-byte
        # (asserted by the id-parity spec: `real_key == Ids.canonical_key(rel_file,
        # symbol)`). `line` is DROPPED from identity so a def that moves within a
        # file keeps its id, and so two same-(file,symbol) raws collapse to one
        # node (first-def-wins). The NUL separator is injective (impossible in a
        # POSIX path or a Ruby symbol).
        def real_key
          "#{rel_file}\x00#{symbol}"
        end
      end

      # A directed call relationship between two RawNode real_keys.
      #
      # `usage` (v0.13-usage / C4, optional): the SPARSE per-edge histogram of
      # how the call sites bundled into this edge consume the callee's result —
      # { :value|:predicate|:effect|:unknown => Integer >= 1 }. A class with
      # zero observed sites is OMITTED, and an edge with nothing classified
      # carries nil, NEVER {} (absent over fabricated). Because classification
      # is total over the sites it reaches, `usage.values.sum == calls` for
      # every edge that CARRIES a histogram.
      #
      # Deliberately NOT defaulted the way `calls` is: nil is the honest
      # absent. The two SYNTHESIZED edge producers (organizer / generated) mint
      # their edges from a DSL declaration with no AST call site behind them,
      # so they keep their two-kwarg construction and get `usage: nil` for
      # free — there is no position to read, so there is no usage.
      #
      # `evidence`: nil when proven from source; :observed or :asserted when
      # every call site on the edge rests on a type seen at run time or
      # recorded by hand (ReceiverTyping::Evidence). Written as the graph 1.11
      # edge `provenance` (`observed_type` / `asserted_type`).
      RawEdge = Struct.new(:from_key, :to_key, :calls, :usage, :evidence, keyword_init: true) do
        def initialize(*)
          super
          self.calls ||= 1
        end
      end

      # An entrypoint, referenced by the real_key of its RawNode.
      RawEntrypoint = Struct.new(:node_key, keyword_init: true)

      # The nodes that run when a class is `self`, split into the class's own
      # methods and the ones it inherits or includes (Ruby::ClassGroups).
      # Classes are named the way node rollups name them, (file, symbol); the
      # parent is nil when the superclass is not application code.
      RawClassGroup = Struct.new(
        :class_rel_file, :class_line, :class_symbol,
        :parent_rel_file, :parent_line, :parent_symbol,
        :own, :inherited,
        keyword_init: true
      )
    end
  end
end
