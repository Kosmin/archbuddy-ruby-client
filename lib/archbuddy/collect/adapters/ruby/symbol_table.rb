# frozen_string_literal: true

require "set"
require_relative "profile"
require_relative "class_hierarchy"
require_relative "grape_dsl"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # Catalogue of every class/module and method definition discovered by
        # the DefinitionPass (Pass 1). The ResolutionPass (Pass 2) consults it to
        # decide whether a call site targets an app symbol we actually know.
        class SymbolTable
          # A defined class or module, with the metadata the resolver needs.
          # `mixins` (default []) is the L14 general mixin capture: the literal
          # module constants this class `include`s/`prepend`s/`extend`s, in
          # source order. Only provable literal-constant arguments land here
          # (dynamic mixins are declined by the DefinitionPass — L4).
          ClassEntry = Struct.new(
            :fq_name, :rel_file, :line, :superclass, :mixins, keyword_init: true
          ) do
            def initialize(*)
              super
              self.mixins = [] if mixins.nil?
            end

            # `active_record?` / `controller?` USED TO LIVE HERE. They moved up
            # onto SymbolTable (see #active_record_class? / #controller_class?)
            # because both are now PROFILE questions and a ClassEntry is a bare
            # Struct with no profile in scope — the alternative was giving every
            # entry its own copy of the profile.
            #
            # True when this class is a Grape API (`class Foo < Grape::API`).
            # Grape endpoint verb-blocks live directly inside such a class; the
            # DefinitionPass mints a synthetic endpoint MethodEntry per block.
            def grape_api?
              GrapeDsl.grape_api_superclass?(superclass)
            end
          end

          # A defined method. `singleton` distinguishes `Foo.x` (true) from
          # `Foo#x` (false). `owner_fq` is the enclosing class/module fq name.
          # `branches`/`decisions` are the opaque per-method path-cost integers
          # computed by the BranchCounter (P3+P9): branches = use cases through
          # the body, per PathCount (default 1), decisions = raw decision-point count
          # (default 0).
          # `endpoint` (default false) marks a synthetic Grape endpoint handler
          # block minted by the DefinitionPass — it has no DefNode of its own but
          # IS an addressable node (kind:"endpoint") and an entrypoint, and its
          # block body resolves to real edges in Pass 2.
          # `entrypoint_category` (default nil) is the ingress category a root
          # seeder stamped on this method (v0.10 W1-B, e.g. :jobs). nil = not a
          # seeded root. Written ONLY via SymbolTable#mark_entrypoint.
          # `outcome_classes` (v0.12 L16) is the Layer-1 outcome-class token
          # array computed by the OutcomeArityCounter over the same body the
          # BranchCounter walks; all three mint kinds stamp it (nil only on
          # hand-built entries — the ArityResolver treats nil as unresolved,
          # never fabricates).
          # `escapes` (v0.12 L18, default false) marks a def whose internal
          # path-selection escapes the definition boundary (yield / used-&blk
          # / block_given? / callable-param.call / dynamic meta-send) —
          # computed by the EscapeScanner; never fabricated true.
          # `flow` is the PathCount expression of the body, its call slots still
          # holding their Prism call nodes; nil for methods with no parsed body.
          # `returns` is the one expression the body returns (ReturnExpression),
          # or nil when it has several exits or none that can be read.
          # `source_digest` is the digest of the method's own `def ... end`
          # (TypeRecords.digest): a recorded type of its parameters or return
          # value holds only while it is unchanged.
          MethodEntry = Struct.new(
            :fq_symbol, :owner_fq, :name, :singleton, :rel_file, :line,
            :branches, :decisions, :endpoint, :entrypoint_category,
            :outcome_classes, :escapes, :flow, :returns, :source_digest,
            keyword_init: true
          ) do
            def initialize(*)
              super
              self.endpoint = false if endpoint.nil?
              self.escapes  = false if escapes.nil?
            end
          end

          # `profile` is THE ONE SEAM by which engine-shipped ecosystem
          # vocabulary reaches the collector (configurator W2). It defaults to
          # the shipped reference profile so every existing caller — and every
          # spec that news a bare table — is unaffected; there is deliberately
          # NO `nil ⇒ hardcoded vocab` fallback, so a profile that fails to
          # load raises here rather than silently reviving the old constants.
          # `ancestry` is the OPTIONAL reflection-supplied {class => superclass}
          # map (reflection manifest schema 5). It exists because a REOPENED
          # class carries no superclass in the source in front of us, so the
          # static chain for such a class is a single step long. Defaults to
          # `{}` — the exact pre-reflection behaviour — so a project that never
          # booted, and every spec that news a bare table, is unaffected.
          # `associations` is the OPTIONAL reflection-supplied association table
          # (Reflect::Associations): which class `order.customer` returns.
          # nil when reflection did not run or predates manifest schema 6.
          def initialize(profile: nil, ancestry: nil, associations: nil)
            @profile = profile || Profile.reference
            @ancestry = ancestry || {}
            @associations = associations
            @classes = {}  # fq_name => ClassEntry
            @methods = {}  # fq_symbol => MethodEntry
            # Routed-action pairs seeded by RouteCatalogue (W4). Stored as a Set
            # of "ControllerFq#action" strings; gated on table.method? before
            # insertion so only provably-defined pairs land here.
            @routed_actions = Set.new
            # Categorized ingress roots seeded by root seeders (v0.10 W1-B).
            # fq_symbol => category symbol (e.g. :jobs). One write per fq —
            # first write wins, per the deterministic ingress precedence
            # (seeders run in registry order = precedence order).
            @entrypoint_categories = {}
          end

          attr_reader :classes, :methods, :profile, :ancestry

          def add_class(entry)
            # First definition wins for metadata (reopened classes keep the
            # original def site for a stable class rollup id).
            @classes[entry.fq_name] ||= entry
          end

          def add_method(entry)
            @methods[entry.fq_symbol] ||= entry
          end

          # L14 general mixin capture: append a module fq onto an ALREADY
          # registered class entry. `add_class` is first-wins (`||=`), so a
          # reopened class body ACCUMULATES its mixins onto the original entry.
          # Unknown class (e.g. a top-level `include`) => no-op, never
          # fabricated.
          def add_mixin(class_fq, module_fq)
            entry = @classes[class_fq]
            entry.mixins << module_fq if entry
          end

          def class_for(fq_name)
            @classes[fq_name]
          end

          # True when some application method has this name.
          def method_name?(name)
            (@method_names ||= @methods.each_value.map(&:name).to_set).include?(name)
          end

          def method_for(fq_symbol)
            @methods[fq_symbol]
          end

          def method?(fq_symbol)
            @methods.key?(fq_symbol)
          end

          # Routed-action accessors (W4 — RouteCatalogue seeder). Records a
          # (controller_fq, action) pair that the RouteCatalogue confirmed is
          # provably wired AND whose method exists in the table (L2 gate applied
          # by the catalogue before calling here).
          def add_routed_action(controller_fq, action)
            @routed_actions << "#{controller_fq}##{action}"
          end

          def routed_action?(fq_symbol)
            @routed_actions.include?(fq_symbol)
          end

          # Categorized-entrypoint accessors (v0.10 W1-B — root seeders).
          # Records that `fq_symbol` is an ingress root of `category` (plural
          # vocab, e.g. :jobs). Guarded twice:
          #   - L4 belt-and-braces: records ONLY when the method provably
          #     exists in the table (seeders also gate before calling here).
          #   - ONE write per fq: the FIRST category stamped wins (registry
          #     order = the deterministic ingress precedence); later marks
          #     for an already-categorized fq are IGNORED, so per-category
          #     sums never double-count.
          def mark_entrypoint(fq_symbol, category)
            return unless method?(fq_symbol)
            return if @entrypoint_categories.key?(fq_symbol)

            @entrypoint_categories[fq_symbol] = category
            method_for(fq_symbol).entrypoint_category = category
          end

          # The seeded ingress category for `fq_symbol`, or nil when the
          # method is not a categorized root (nil-tolerant read — L2).
          def entrypoint_category(fq_symbol)
            @entrypoint_categories[fq_symbol]
          end

          # Walk the superclass chain testing a predicate; used so a model that
          # extends an intermediate AR subclass still counts as ActiveRecord.
          #
          # THE CHAIN CONTINUES PAST THE PARSED CLASSES, through `superclass_of`,
          # and that is the whole reason this is not a three-line loop. A class
          # defined in a sibling engine and merely REOPENED here parses as
          # `superclass = nil`, so the source-only walk ends on step one and the
          # predicate answers false for a class that plainly satisfies it.
          # Measured on one service: 215 of 997 parsed classes are ORM models in
          # exactly that shape, and the graph held 19 database nodes.
          #
          # ONLY `chain_any?` GETS THE REFLECTION FALLBACK — `ancestor_method_fq`
          # deliberately does not. The two ask different questions. This one asks
          # a superclass-only question ("is an ORM base anywhere above me"), which
          # superclass-only data answers exactly. Method lookup has to run the
          # real MRO, mixins included, and reflection supplies no mixin order, so
          # a chain extended there could name a superclass method where an
          # included module's would actually run. Declining is the honest answer.
          def chain_any?(fq_name)
            seen = {}
            current = fq_name
            while current && !seen[current]
              seen[current] = true
              entry = chain_entry(current) or break
              return true if yield(entry)

              current = entry.superclass
            end
            false
          end

          # The chain step for `name`: the parsed entry, with its superclass
          # FILLED IN from reflection when source recorded none; or, when the
          # name was never parsed here at all, a synthetic entry carrying the one
          # thing reflection knows about it. nil ends the walk.
          #
          # FILLING THE LINK RATHER THAN CHANGING WHAT IS YIELDED is what keeps
          # this a local fix. Every predicate built on `chain_any?` reads
          # `entry.superclass`; had the walk started yielding bare names instead,
          # all three call sites would have had to be rewritten and each would
          # have quietly gained a self-match (`ApplicationRecord` answering true
          # to "is an ORM base above you"). The chain was never wrong about what
          # to test — it was missing one edge.
          #
          # PARSED WINS, always. Reflection describes a boot that may have loaded
          # a different revision than the source in front of us, so it may only
          # ever supply a link source did not have, never overrule one it did.
          #
          # WIDENED ONLY WHERE REFLECTION SPOKE. An unparsed name with no
          # ancestry entry still ends the walk exactly as before, so a collection
          # with no manifest — every spec that news a bare table, every project
          # that cannot boot — takes the identical path it always did.
          def chain_entry(name)
            entry = @classes[name]
            link  = @ancestry[name]
            return entry if entry && (entry.superclass || link.nil?)
            return nil if entry.nil? && link.nil?

            ClassEntry.new(fq_name: name, rel_file: entry&.rel_file, line: entry&.line,
                           superclass: entry&.superclass || link, mixins: entry&.mixins)
          end

          # Sibling of `chain_any?` for mixins (L14): walk the SAME superclass
          # chain, but test the predicate against each class's captured
          # `mixins` entries — so a base-class mixin
          # (`class A; include M; end; class B < A; end`) is inherited by
          # subclasses. A general primitive, not job-specific: consumers decide
          # which module names matter. Unknown fq / empty chain / no mixins
          # anywhere => false (never a fabricated true).
          def chain_any_module?(fq_name)
            seen = {}
            current = @classes[fq_name]
            while current && !seen[current.fq_name]
              return true if current.mixins.any? { |mixin_fq| yield(mixin_fq) }

              seen[current.fq_name] = true
              current = @classes[current.superclass]
            end
            false
          end

          # RESOLVE `name` along the ancestor chain: the fq symbol of the method
          # an instance of `fq_name` would actually run, or nil.
          #
          # The third sibling of the two primitives above, and the one that
          # answers a receiverless call rather than a class predicate. `include
          # Segmentation::Snowflake` puts `snowflake_client` on every including
          # class; the enclosing-class rule looks only at the class's OWN parsed
          # methods, so those calls resolved to nothing. Measured on one service
          # they are 506 of the 920 call sites where real complexity could still
          # be hiding — the single largest remaining category, and NONE of them
          # has its target on the calling class, so no amount of tightening the
          # own-class rule would reach them.
          #
          # NEEDS NO REFLECTION. `mixins` and `superclass` are captured from
          # literal `include`/`<` in source, so this works on an application that
          # cannot boot — and it is exact where a name-keyed reflection lookup
          # would be a guess.
          #
          # MRO ORDER, not convenience order: Ruby resolves the class itself,
          # then its modules in REVERSE inclusion order (the last `include`
          # wins), then repeats up the superclass chain. Walking mixins before
          # the superclass matters whenever both define the name — picking the
          # superclass would name a method that never runs.
          #
          # A module's own `include`s are NOT followed. That is a real limit,
          # recorded rather than hidden: nesting modules this way is rare, and
          # declining leaves the call unresolved instead of resolving it wrongly.
          def ancestor_method_fq(fq_name, name)
            seen = {}
            current = @classes[fq_name]
            while current && !seen[current.fq_name]
              seen[current.fq_name] = true

              if (hit = method_on(current.fq_name, name))
                return hit
              end

              current.mixins.reverse_each do |mixin_fq|
                if (hit = method_on(mixin_fq, name))
                  return hit
                end
              end

              current = @classes[current.superclass]
            end
            nil
          end

          # A class method `name` defined by `fq_name` or a superclass, nearest
          # first: `Report.build` where only `Report`'s base defines
          # `def self.build`. Walks the superclass links with full names.
          def singleton_ancestor_fq(fq_name, name)
            seen = {}
            cls = fq_name
            while cls && !seen[cls]
              seen[cls] = true
              hit = "#{cls}.#{name}"
              return hit if method?(hit)

              cls = hierarchy.parent(cls)
            end
            nil
          end

          # The association `name` declares on `fq_name` or a superclass, nearest
          # first, or nil. Reflection records each model's associations, inherited
          # ones included; the walk covers a class known only by its parent.
          def association(fq_name, name)
            return nil if @associations.nil?

            seen = {}
            cls = fq_name
            while cls && !seen[cls]
              seen[cls] = true
              hit = @associations.fetch(cls, name)
              return hit if hit

              cls = hierarchy.parent(cls)
            end
            nil
          end

          # The DOWNWARD walk, the counterpart of ancestor_method_fq: every
          # class inheriting from `fq_name`, at any depth. Built once per table,
          # on first use — the table is complete by then (definitions are all
          # registered before any call is resolved).
          def descendants(fq_name)
            hierarchy.descendants(fq_name)
          end

          # Superclass links with full names, both directions. Built once, on
          # first use.
          def hierarchy
            @hierarchy ||= ClassHierarchy.new(self)
          end

          # Instance before singleton, mirroring the enclosing-class rule.
          def method_on(owner_fq, name)
            instance_fq = "#{owner_fq}##{name}"
            return instance_fq if @methods.key?(instance_fq)

            singleton_fq = "#{owner_fq}.#{name}"
            singleton_fq if @methods.key?(singleton_fq)
          end

          # The chain-walked ORM / controller discriminators. Both read the
          # profile (ORM + controller base classes, and the controller NAME
          # SUFFIX convention) — the predicates they replaced on ClassEntry
          # asked the same questions of hardcoded constants.
          def active_record_class?(fq_name)
            chain_any?(fq_name) { |entry| @profile.orm_base?(entry.superclass) }
          end

          def controller_class?(fq_name)
            chain_any?(fq_name) do |entry|
              @profile.controller_base?(entry.superclass) ||
                @profile.controller_name_suffix?(entry.fq_name)
            end
          end
        end
      end
    end
  end
end
