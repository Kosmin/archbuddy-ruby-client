# frozen_string_literal: true

require "prism"
require_relative "vocab"
require_relative "probe"
require_relative "boundary_rules"
require_relative "receiver_shape"
require_relative "receiver_typing"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # Pure tiered decision logic (D24). Given a call site and its enclosing
        # context, decide what the call resolves to WITHOUT touching the AST
        # walk or mutating state — so each tier is independently testable.
        #
        # The single source of truth for "what kind of thing did this call hit".
        # NEVER fabricates an edge: an unknown call routes to the shared external
        # sink, metaprogramming yields :metaprogramming (no edge), operators are
        # dropped (:drop).
        class RubyResolver
          # Context for a single call site.
          #   name              => Symbol/String method name
          #   receiver          => the Prism receiver node (or nil for implicit self)
          #   enclosing_class   => fq name of the class the call lexically sits in (or nil)
          #   table             => SymbolTable
          #   node              => the raw Prism::CallNode for this call site (or
          #                        nil); probes read node.arguments / node.block.
          #                        Base tiers ignore it.
          #   type_scope        => read-only view of the conservative intra-procedural
          #                        type scope (L1) for THIS call site: a Hash merging
          #                        the current method's local-var types over the
          #                        enclosing class's ivar + memoized-accessor-return
          #                        types ({ "x" => "Const", "@y" => "Const::Path",
          #                        "accessor" => "Const" }). nil/empty when no types
          #                        are tracked. Consumed ONLY by R4.5 (typed receiver).
          CallContext = Struct.new(
            :name, :receiver, :enclosing_class, :table, :node, :type_scope, :locals, keyword_init: true
          )

          # A resolution outcome.
          #   tier       => Symbol describing which rule fired (for debugging/tests)
          #   action     => :edge | :drop | :metaprogramming | :external
          #   target_fq  => fq symbol of the resolved app target (for :edge to a known method)
          #   kind       => contract node kind for the *target* when synthesizing it
          #                 (:db_op / :external); nil when target is an existing method node
          #   provenance => Symbol naming the probe that produced this resolution
          #                 (e.g. :grape), or nil for base tiers. Trust/diagnostics
          #                 ONLY — never reaches graph.yml.
          #   egress_category => v0.10 W2-C (L16/L18): OPTIONAL egress category
          #                 (:http / :gem / :queue) enriching an :external
          #                 action. Set ONLY by the EgressProbe on a provable
          #                 literal-constant receiver; nil everywhere else
          #                 (base tiers never set it — the call stays the
          #                 generic <external> bucket).
          #   cco_role   => configurator W3 (C6/C7): OPTIONAL INERT crossing-role
          #                 tag ("action"/"configuration"/"no_io") read from the
          #                 PROFILE's per-verb `role` field. Set on db_op
          #                 resolutions (from the ORM verb table) and by the
          #                 EgressProbe on an :http crossing (from the egress
          #                 verb table). nil = the profile declares no role for
          #                 this verb — never defaulted, never guessed. Nothing
          #                 in either repo reads it to decide anything.
          #   overrides  => for an :edge, the SUBCLASS methods that may run instead
          #                 of target_fq when the receiver may be a subclass
          #                 instance (ReceiverTyping::Dispatch). nil = target_fq
          #                 is the only method this call can run.
          Resolution = Struct.new(
            :tier, :action, :target_fq, :kind, :provenance, :egress_category, :cco_role,
            :overrides, :evidence, keyword_init: true
          )

          # The tier name the R9 fallthrough stamps. Named as a CONSTANT so the
          # "this call site went unresolved" question has ONE producer:
          # ReceiverShapeTally reads it rather than re-typing the symbol, and a
          # rename here can no longer silently empty that tally (configurator W4
          # / C13).
          UNRESOLVED_TIER = :external

          def initialize(table, probes: [], reflection: nil, traced_types: nil, records: nil)
            @table  = table
            @probes = probes
            # OPTIONAL boot-reflection method table. nil when reflection did not
            # run (it is an ENRICHMENT, never a prerequisite) — every rule below
            # behaves exactly as before in that case.
            @reflection = reflection
            # OPTIONAL observed return types from `archbuddy trace`. nil is the
            # NORMAL case — no trace has been run — and every rule behaves
            # exactly as before then. See R4.9.
            @traced_types = traced_types
            @dispatch = ReceiverTyping::Dispatch.new(table, reflection: reflection)
            @typer    = ReceiverTyping::Typer.default(table: table, dispatch: @dispatch,
                                                     traced_types: traced_types, records: records)
          end

          # The proven type of the value `ctx.receiver` names, or nil.
          # @param ctx [CallContext]
          # @return [ReceiverTyping::ReceiverType, nil]
          def type_of_value(ctx)
            @typer.first_type(ctx)
          end

          # @param ctx [CallContext]
          # @return [Resolution]
          def resolve(ctx)
            name = ctx.name.to_s

            # R0: operator deny-list — drop entirely (D36).
            return drop(:operator) if profile.operator?(name)

            # R1: metaprogramming — flag, emit NO edge (we can't know the target).
            # NARROWED (v0.10 W1-D, L21): flag ONLY when the meta call is
            # DYNAMIC. A resolvable-dispatch verb (`send`/`public_send`/`__send__`)
            # with a literal Symbol/String first arg is statically resolvable —
            # it falls through the tiers to R5 where MetaSendProbe rewrites it
            # to the direct call (gated on table.method?), else R9 <external>.
            # This also fixes the latent name-before-receiver FP: a domain
            # class's OWN `def send`/`try` invoked with a literal arg now
            # resolves via the normal machinery instead of being mis-flagged.
            # `define_method`/`method_missing`/`*_eval`/`instance_exec`/
            # `const_get`... stay ALWAYS-flagged (they are dynamic-dispatch
            # verbs the profile does NOT also list as resolvable).
            return meta(:metaprogramming) if dynamic_meta?(ctx, name)

            # R1.5: DECLARED BOUNDARY (configurator W4 / C9). ABOVE R2..R4.5,
            # unlike an R5 probe, because a declaration must beat an inference or
            # it is not a declaration. The tier's ENTIRE body — three
            # granularities, their precedence, the closed-category gate and the
            # kind:/egress_category: pairing — lives in BoundaryRules; this file
            # learns nothing about crossings.
            #
            # TWO lines, not one, for a PARSE-ORDER reason and no other:
            # `return x if (x = …)` is a NameError in Ruby (the modifier's local
            # is not yet declared when the `return` is parsed). Both lines are
            # pure delegation — no branch on category, kind or role lives here.
            declared = BoundaryRules.resolve(ctx, profile)
            return declared if declared

            # R2: db_op via CLASS CONTEXT. The verified gotcha: `where` inside
            # `def self.x` of an AR subclass has receiver = nil (implicit self),
            # so we must consult the enclosing class. Only for a receiver over
            # the class's own records — self, or query verbs chained from it
            # (`where(...).order(...).limit`): `line_items.where` inside Order
            # queries LineItem, not Order, and is the typed tiers' to prove.
            if own_records?(ctx.receiver) && active_record_context?(ctx) && profile.orm_method?(name)
              return Resolution.new(
                tier: :db_op_class_context, action: :external, # synthesized sink-like node
                target_fq: db_op_symbol(ctx, name), kind: "db_op",
                cco_role: profile.orm_role(name)
              )
            end

            # R3–R4.9: TYPED RECEIVER. Which class is the receiver, and which
            # method does that make this call run? Each way of proving a type is
            # one strategy (ReceiverTyping::Strategies), asked in order of
            # evidence strength by the Typer; Dispatch turns a proven type into
            # an edge, a db_op or a proven crossing. The tiers this replaced —
            # self (R3/R3.4/R3.5), constant (R4/R4.6), ORM chain (R4.4), declared
            # variable (R4.5/R4.7) and runtime-observed (R4.9) — keep their tier
            # names, so a resolution still says which rule fired.
            typed = @typer.first_resolved(ctx) { |type| @dispatch.resolve(type, name) }
            return typed if typed

            # R4.8: an ActiveRecord ASSOCIATION reached through a receiver whose
            # type we cannot prove — `order.line_items` where `order` came from a
            # parameter or a query, which is the ordinary case. No typed strategy
            # can fire (no provable type) and the association would otherwise
            # vanish into the unresolved sink, which is why 69 known relations
            # produced ZERO db_op nodes. AFTER every typed strategy, including
            # the runtime-observed one, because a name match is weaker evidence
            # than any proof.
            #
            # Resolved by NAME, but only under a strict uniqueness guard: the name
            # must be declared as a relation by exactly ONE class in the whole
            # corpus. Bare name lookup is worthless in general (`call` is declared
            # by 129 classes), but relation names are domain nouns and 85% are
            # unique. A colliding name is left UNRESOLVED rather than guessed.
            if @reflection && !self_receiver?(ctx.receiver) &&
               (owner = @reflection.sole_relation_owner(name))
              return Resolution.new(
                tier: :reflect_relation_by_name, action: :external,
                target_fq: "#{owner}##{name}", kind: "db_op"
              )
            end

            # R5: framework probes (P1). Recognized framework dynamic-dispatch
            # DSLs resolve to REAL edges the framework PROVABLY wires. Run AFTER
            # all base tiers (never shadow a known app edge) and BEFORE <external>
            # (so a recognized route/job resolves instead of dead-ending). Each
            # probe claims (returns a Resolution, which REPLACES the <external>
            # fallthrough for this call — never stacks a 2nd edge, P6) or declines
            # (nil -> next probe / R9). First non-nil wins (same discipline as R2-R4).
            @probes.each do |probe|
              resolution = probe.resolve(ctx)
              if resolution
                resolution.provenance ||= probe.name # provenance carry (L5/P4)
                return resolution
              end
            end

            # R9: everything unresolved -> the single shared external sink.
            Resolution.new(tier: UNRESOLVED_TIER, action: :external, target_fq: nil, kind: "external")
          end

          private

          # The engine-shipped ecosystem vocabulary, reached through the ONE
          # seam (configurator W2). Read off the table rather than held as a
          # second ivar so the resolver and the table can never disagree about
          # which profile is in force.
          def profile
            @table.profile
          end

          # R1 gate (v0.10 W1-D): a meta call is a DYNAMIC blind spot unless it
          # is a resolvable dispatch verb carrying a literal Symbol/String first
          # argument (MetaSendProbe territory). Verbs the profile lists as
          # RESOLVABLE but not as DYNAMIC (`try`/`try!`) are never flagged here.
          def dynamic_meta?(ctx, name)
            return false unless profile.dynamic_dispatch_verb?(name)
            # send/public_send/__send__ with a leading literal Symbol/String arg
            # are RESOLVABLE (MetaSendProbe handles them at R5) — not a blind spot.
            return false if profile.resolvable_dispatch_verb?(name) && literal_dispatch_arg?(ctx.node)

            true # eval/*_eval/method_missing/const_get/define_method/computed send → dynamic
          end

          # True iff the call node's FIRST argument is a literal Symbol/String.
          # Definition HOISTED to Vocab (v0.12 L18) so the EscapeScanner
          # shares the one spelling; this delegation is behavior-preserving.
          def literal_dispatch_arg?(node)
            Vocab.literal_dispatch_arg?(node)
          end

          def active_record_context?(ctx)
            ctx.enclosing_class && @table.active_record_class?(ctx.enclosing_class)
          end

          # A db_op target symbol in real space. For implicit-self AR calls we key
          # it by the enclosing class so `Invoice.where` and `Order.where` are
          # distinct db_op nodes; the bare method name keeps them readable.
          def db_op_symbol(ctx, name)
            "#{ctx.enclosing_class}.#{name}"
          end

          # C13 hoist: one spelling of "is this receiver self". Implicit-self (a
          # nil receiver) and an explicit `self` are the same thing to every
          # consumer, and ReceiverShape is where that is decided.
          def self_receiver?(receiver)
            ReceiverShape.self?(receiver)
          end

          # Self, or a chain of relation verbs that starts at self.
          def own_records?(receiver)
            node = receiver
            while node.is_a?(Prism::CallNode) && node.block.nil? &&
                  profile.orm_relation_verb?(node.name.to_s)
              node = node.receiver
            end
            self_receiver?(node)
          end

          def edge(tier, target_fq)
            Resolution.new(tier: tier, action: :edge, target_fq: target_fq, kind: nil)
          end

          def drop(tier)
            Resolution.new(tier: tier, action: :drop, target_fq: nil, kind: nil)
          end

          def meta(tier)
            Resolution.new(tier: tier, action: :metaprogramming, target_fq: nil, kind: nil)
          end
        end
      end
    end
  end
end
