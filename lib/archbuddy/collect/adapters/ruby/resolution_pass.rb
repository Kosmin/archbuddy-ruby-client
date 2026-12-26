# frozen_string_literal: true

require "prism"
require_relative "resolver"
require_relative "receiver_shape"
require_relative "return_expression"
require_relative "receiver_shape_tally"
require_relative "grape_dsl"
require_relative "root_dsl/rake_dsl"
require_relative "probes/dispatch_probe"
require_relative "usage_walker"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # Pass 2 (D23): walk call sites inside method bodies and, via the pure
        # RubyResolver, record directed call relationships into an Accumulator.
        #
        # The pass tracks the lexical context (enclosing class fq + current
        # method fq) so the resolver can consult class context (the AR gotcha)
        # and so each edge has a real "from" symbol.
        #
        # Accumulator collects findings in REAL symbol space; the RubyAdapter
        # turns them into Raw* value objects, and only the Anonymizer mints ids.
        class Accumulator
          # db_op / external targets discovered, keyed by their real symbol.
          #   db_ops:    { "Invoice.where" => {class_fq:} }
          #   externals: call records carry {category:, target:} (v0.11 E1);
          #              the adapter mints one sink per distinct pair, plus
          #              the generic <external> for target-less records.
          attr_reader :calls, :db_ops, :meta_sites, :probe_edges,
                      :total_call_sites, :meta_resolved, :egress_counts,
                      :cco_role_unattachable, :receiver_shapes,
                      :usage_unmapped, :self_sites, :type_questions

          def initialize
            @calls       = []          # [{from_fq:, to:{type:, ...}}]
            @db_ops      = {}          # real_symbol => {class_fq:}
            @meta_sites  = []          # [{from_fq:, name:, line:}] (flagged, no edge)
            @probe_edges = Hash.new(0) # { probe_name(Symbol) => count } (diagnostics-only)
            # v0.10 W1-D coverage tallies (L21): the committed dynamic-dispatch
            # coverage tuple's denominator (every call site reaching #record)
            # and the meta-recovered numerator (MetaSendProbe edges).
            @total_call_sites = 0
            @meta_resolved    = 0
            # v0.10 W2-C egress tally (L16, CR-3): { category(Symbol) => count }
            # over every recorded external edge. The untagged/declined bucket
            # is :generic (NOT :unknown — CR-3 vocab lock; :unknown is reserved
            # for "no category data" on the ingress side).
            @egress_counts = Hash.new(0)
            # configurator W3 (C8) — THE DECLARED GAP, COUNTED. A call site
            # whose crossing role cannot ride a node, tallied by REASON:
            #   :queue_dispatch_in_tree — an in-tree enqueue. The DispatchProbe
            #     recovers a real `caller -> Const#perform` EDGE, so there is no
            #     sink node for a role to sit on. The edge is UNCHANGED; this
            #     counter is the honest declaration that the tag cannot reach
            #     it, instead of silently reporting full role coverage.
            # {} when nothing was skipped. Diagnostics-only — never graph.yml.
            #
            # HONESTY NOTE: today this counter is numerically equal to
            # `probe_edges[:sidekiq_dispatch]`, because the in-tree enqueue is
            # the only fork in the family. It is kept as its OWN, reason-keyed
            # tally rather than aliased onto that one because the two answer
            # different questions ("how many edges did this probe recover" vs
            # "how many crossings could the role not reach"), and the second
            # will gain reasons the first never will.
            @cco_role_unattachable = Hash.new(0)
            # v0.13-usage (C1) — THE SECOND DECLARED GAP, COUNTED. A call site
            # the UsageWalker never classified at all, tallied by REASON:
            #   :walker_miss — the site reached #record inside a known method
            #     scope but carried no entry in the per-file usage map. The
            #     EDGE is unchanged; only the per-call-site usage class is
            #     ABSENT. Counting it is what keeps an honest "we could not
            #     tell" distinguishable from a coverage hole in the walker.
            # {} when nothing was missed — a genuine zero is an EMPTY hash,
            # never {walker_miss: 0}. Diagnostics-only — never graph.yml.
            @usage_unmapped = Hash.new(0)
            # configurator W4 (C13): the per-receiver-shape breakdown of the
            # unresolved call sites. COMPOSED, not implemented here — the
            # Accumulator holds one and knows nothing about what it counts or
            # what "unresolved" means. Diagnostics-only, like every counter
            # above it.
            @receiver_shapes = ReceiverShapeTally.new
            # Every call on `self` or `self.class`, resolved or not:
            # { caller fq => [[site, name, form]] }, form "#" (instance method)
            # or "." (class method). Which method such a call runs depends on
            # the subclass `self` is, so the adapter binds these per subclass
            # (SubclassVariants).
            @self_sites = Hash.new { |h, k| h[k] = [] }
            # Which unknown type blocks each unresolved call (TypeQuestions).
            @type_questions = ReceiverTyping::TypeQuestions.new
          end

          def add_self_site(from_fq, site, name, form)
            @self_sites[from_fq] << [site, name, form]
          end

          # configurator W3 (C8): one tally per call site whose role has nowhere
          # to attach. `reason` is a Symbol naming the fork, never a free string.
          def tally_cco_role_unattachable(reason)
            @cco_role_unattachable[reason] += 1
          end

          # v0.13-usage (C1): one tally per call site the walker never
          # classified. `reason` is a Symbol naming the fork, never a free
          # string — the tally_cco_role_unattachable discipline.
          def tally_usage_unmapped(reason)
            @usage_unmapped[reason] += 1
          end

          def tally_probe_edge(probe_name)
            @probe_edges[probe_name] += 1
          end

          def tally_call_site
            @total_call_sites += 1
          end

          def tally_meta_resolved
            @meta_resolved += 1
          end

          # v0.10 W2-C: one tally per recorded external edge; a nil category
          # (base-tier R9 fallthrough / probe decline) buckets under :generic.
          def tally_egress(category)
            @egress_counts[category || :generic] += 1
          end

          # `usage` (v0.13-usage / C1, optional): the PER-CALL-SITE usage class
          # (:value/:predicate/:effect/:unknown) the UsageWalker derived from
          # this site's AST position, or nil when the site was never classified
          # (the declared gap, tallied as :walker_miss). It rides at the TOP
          # LEVEL of the call record, NOT inside `to:` — it describes the call
          # SITE, not the target.
          # `site` is the Prism call node itself — the same object PathCount left
          # as a slot in the caller's flow, so the adapter can put this edge's
          # target into the arm that makes the call.
          # `evidence` (ReceiverTyping::Evidence): nil when the call site is
          # proven from source, :observed / :asserted when it rests on a type
          # seen at run time or recorded by hand.
          def add_method_edge(from_fq, to_fq, usage: nil, site: nil, evidence: nil)
            @calls << { from_fq: from_fq, to: { type: :method, fq: to_fq }, usage: usage, site: site,
                        evidence: evidence }
          end

          # db_ops collapse by Class.method (resolver db_op_symbol), so one node
          # fields many call sites. A db_op is a plain COST-1 terminal (L3) — no
          # write-specificity / sink_open is derived or carried.
          #
          # `cco_role` (configurator W3 / C6, optional): the profile's INERT
          # role for the ORM verb. HOMOGENEOUS BY CONSTRUCTION — the db_op
          # symbol already embeds the method (`Class.method`), so every call
          # site collapsing onto one node carries the same verb and therefore
          # the same role. No aggregation is needed or performed here.
          # `usage` (v0.13-usage / C1): per-call-site, top-level — see
          # add_method_edge. Deliberately NOT folded into `@db_ops[symbol]`:
          # the HOMOGENEOUS-BY-CONSTRUCTION note above is about the ORM VERB,
          # which usage explicitly is not — many sites collapsing onto one
          # db_op node can consume its result differently.
          def add_db_op_edge(from_fq, symbol, class_fq, cco_role: nil, usage: nil, site: nil, evidence: nil)
            @db_ops[symbol] ||= { class_fq: class_fq, cco_role: cco_role }
            @calls << { from_fq: from_fq, to: { type: :db_op, fq: symbol }, usage: usage, site: site,
                        evidence: evidence }
          end

          # `category` (v0.10 W2-C, optional): the EgressProbe's egress
          # category (:http/:gem/:queue) or nil for the generic bucket.
          # `target` (v0.11 E1, optional): the probe's normalized literal
          # constant FQ, or nil (base-tier R9 fallthrough). Both ride the call
          # record so the adapter can route the edge to the matching
          # per-target external sink: { type: :external, category: Symbol|nil,
          # target: String|nil }.
          # `cco_role` (configurator W3 / C7, optional): the PER-CALL-SITE role.
          # Many call sites merge into one per-target sink, so unlike db_ops
          # this one is NOT homogeneous by construction — it rides the call
          # record and EgressRoleAggregate decides what (if anything) the sink
          # may be stamped with.
          # `name` (v0.13-locality, optional): the CALLED method name. Carried so
          # an UNRESOLVED external can mint its own analysis-boundary sink per
          # (caller, name) rather than sharing one global node.
          # `usage` (v0.13-usage / C1): per-call-site, top-level — see
          # add_method_edge.
          def add_external_edge(from_fq, category: nil, target: nil, cco_role: nil, name: nil,
                                usage: nil, site: nil)
            @calls << { from_fq: from_fq,
                        to: { type: :external, category: category, target: target,
                              cco_role: cco_role, name: name },
                        usage: usage, site: site }
          end

          def flag_metaprogramming(from_fq, name, line)
            @meta_sites << { from_fq: from_fq, name: name, line: line }
          end
        end

        # L1 pre-scan visitor (two-sub-pass). Walks ONE class body collecting,
        # for that class only:
        #   - ivar_types:       every `@x = Const.new` / `@x ||= Const.new`
        #   - accessor_returns: instance methods that return a `Const.new`
        #                       (memoized accessor: `def svc; @svc ||=
        #                       Const.new; end`, plain `@x = Const.new`, or a
        #                       bare `Const.new`), read by ReturnExpression.
        # It does NOT descend into nested class/module bodies (each nested class
        # gets its own pre-scan from the main visitor) so ivars never leak across
        # class boundaries. Pure collector — never edges, never BranchCounter.
        class ClassTypeScanner < Prism::Visitor
          def initialize(ivar_types, accessor_returns, const_new_fq)
            @ivar_types       = ivar_types
            @accessor_returns = accessor_returns
            @const_new_fq     = const_new_fq
            super()
          end

          # Do NOT recurse into nested classes/modules — their ivars/accessors
          # belong to a different scope (handled by the main visitor's pre-scan).
          def visit_class_node(_node); end
          def visit_module_node(_node); end

          def visit_instance_variable_write_node(node)
            record_ivar(node.name.to_s, @const_new_fq.call(node.value))
            super
          end

          def visit_instance_variable_or_write_node(node)
            record_ivar(node.name.to_s, @const_new_fq.call(node.value))
            super
          end

          def visit_def_node(node)
            # Memoized / const-returning accessor: instance method (nil receiver)
            # whose last body statement evaluates to a `Const.new`.
            if node.receiver.nil?
              fq = accessor_return_fq(node)
              record_accessor(node.name.to_s, fq) if fq
            end
            super
          end

          private

          def record_ivar(name, fq)
            return if fq.nil?

            if @ivar_types.key?(name) && @ivar_types[name] != fq
              @ivar_types.delete(name) # conflict -> decline
            else
              @ivar_types[name] = fq
            end
          end

          def record_accessor(name, fq)
            if @accessor_returns.key?(name) && @accessor_returns[name] != fq
              @accessor_returns.delete(name) # conflict -> decline
            else
              @accessor_returns[name] = fq
            end
          end

          # The const FQ a method returns, when its returned expression
          # (ReturnExpression — the one rule for what a method returns) is
          # exactly a `Const.new`, directly or through `@x ||=` / `@x =`.
          def accessor_return_fq(node)
            expr = ReturnExpression.of(node.body)
            expr && @const_new_fq.call(expr)
          end
        end

        class ResolutionPass < Prism::Visitor
          # `rel_file` (v0.10 W2-B, optional): the fragment's repo-relative
          # path. Only consulted by the rake mirror push (RakeDsl.rake_file?
          # guard) — nil (the historical construction) simply never
          # recognizes rake, leaving all prior behavior untouched.
          # `parameter_types` ({fq => {param => ReceiverType}}) seeds each
          # method's parameters on entry; `evidence` (ParameterEvidence)
          # collects what this round's calls prove for the next. Both
          # optional: without them parameters stay unknown, as before.
          def initialize(symbol_table, accumulator, probes: [], rel_file: nil, reflection: nil,
                         traced_types: nil, parameter_types: {}, evidence: nil, records: nil)
            @table     = symbol_table
            @acc       = accumulator
            # OPTIONAL boot-reflection table, forwarded to the resolver's R3.5
            # tier. nil (the historical construction) leaves every rule untouched.
            @resolver  = RubyResolver.new(symbol_table, probes: probes, reflection: reflection,
                                          traced_types: traced_types, records: records)
            @rel_file  = rel_file
            @namespace = []
            @method_stack = [] # fq symbols of enclosing methods
            @param_stack  = [] # parameter names of enclosing defs (TypeQuestions)
            @block_names  = [] # variables the enclosing blocks declare
            # Grape handler-context tracking (W2) — MIRRORS DefinitionPass so the
            # endpoint FQ pushed here is byte-identical to the FQ minted there
            # (F5 ordinal parity): per-Pass-instance (per-file) state, same
            # source-order ordinals over the same parsed array in the same order.
            @grape_stack   = [] # class_fq strings of enclosing Grape::API classes
            @verb_ordinals = Hash.new(0) # [class_fq, verb] => next ordinal
            # Rake task-context tracking (v0.10 W2-B) — MIRRORS DefinitionPass
            # so the task FQ pushed here is byte-identical to the FQ minted
            # there (F5 ordinal parity): same per-file lifecycle, same
            # (namespace, name) ordinal keying over the same AST order.
            @rake_stack    = [] # literal namespace labels of enclosing `namespace` blocks
            @task_ordinals = Hash.new(0) # [namespace_path, task_name] => next ordinal
            # Conservative intra-procedural type scope (L1). Per-Pass-instance
            # (per-file) lifecycle, symmetric with @verb_ordinals (F5) — NEVER
            # global. Records ONLY exact `Const.new` assignments so R4.5 can
            # resolve typed-receiver call sites to REAL edges via the existing
            # SymbolTable#method? gate (never fabricated).
            #   @local_types       => { "x" => "Const" } — reset per def / per
            #                         Grape verb-block (a fresh method scope).
            #   @ivar_types        => { class_fq => { "@x" => "Const" } } —
            #                         accumulated per class via the pre-scan.
            #   @accessor_returns  => { class_fq => { "svc" => "Const" } } —
            #                         memoized-accessor return types, per class.
            # v0.13-usage (C3): the per-file call-site usage map,
            #   { Prism node_id => :value|:predicate|:effect|:unknown }
            # filled by a read-only PRE-SCAN at each of the three places this
            # pass opens a fresh method scope, and read O(1) by the generic
            # call path. Per-Pass-instance (per-file) lifecycle, symmetric with
            # @verb_ordinals / @local_types — NEVER global. A PLAIN Hash on
            # purpose: a default proc would CREATE an entry on a miss, which is
            # exactly the fabrication the :walker_miss tally exists to avoid.
            @usage_by_node    = {}
            @local_types      = {}
            # What each local was assigned, typed by the whole typer (any value
            # a rule can prove, not only `Const.new`) — ReceiverTyping::LocalScope.
            @locals           = ReceiverTyping::LocalScope.new
            @ivar_types       = Hash.new { |h, k| h[k] = {} }
            @accessor_returns = Hash.new { |h, k| h[k] = {} }
            @parameter_types  = parameter_types
            @evidence         = evidence
            @records          = records
            # Block parameters typed from the relation the block iterates,
            # keyed by the block node until the walk reaches it.
            @block_elements   = ReceiverTyping::BlockElements.new(symbol_table, type_of: ->(v) { value_type(v) })
            @block_seeds      = {}.compare_by_identity
            super()
          end

          def visit_module_node(node)
            push_namespace(node.constant_path.slice) { super }
          end

          def visit_class_node(node)
            superclass = node.superclass && node.superclass.slice
            push_namespace(node.constant_path.slice) do
              # TWO-SUB-PASS (L1, ledger watch-item a): pre-scan the WHOLE class
              # body to collect ivar + memoized-accessor-return types BEFORE the
              # resolving walk, so a reader method appearing in source BEFORE the
              # writer/accessor still sees the class-scoped types (source-order
              # independent). Pure type collection — never touches BranchCounter.
              prescan_class_types(node, current_namespace)

              if GrapeDsl.grape_api_superclass?(superclass)
                @grape_stack.push(current_namespace)
                begin
                  super
                ensure
                  @grape_stack.pop
                end
              else
                super
              end
            end
          end

          def visit_def_node(node)
            owner_fq  = current_namespace
            singleton = !node.receiver.nil?
            sep       = singleton ? "." : "#"
            fq_symbol = owner_fq.empty? ? node.name.to_s : "#{owner_fq}#{sep}#{node.name}"

            @method_stack.push(fq_symbol)
            @param_stack.push(node.parameters ? ReceiverTyping::ParameterSignature.of(node.parameters).names : [])
            # Locals never leak across methods (L1): reset on def entry. The
            # class-scoped ivar/accessor maps (built by the pre-scan) persist.
            reset_locals!
            enter_parameters(fq_symbol, node.parameters)
            # v0.13-usage (C3): the usage class is PRE-COMPUTED per scope, not
            # tracked on a stack while we walk. Prism's visitor hands
            # visit_call_node no parent context, so a stack would mean
            # replacing every blanket `super` with hand-written per-child
            # descent across ~35 node classes — and a single forgotten child
            # field deletes real edges from the graph. A read-only pre-scan
            # cannot lose an edge; its worst failure is an ABSENT usage, which
            # we count (usage_unmapped) instead of guessing. Measured on two
            # production Ruby codebases of very different size, ~14% of call
            # sites are honestly unclassifiable (two irreducible cases: the
            # implicit def tail and a block tail, both decided by a caller we
            # are not allowed to look at); a mechanism whose bugs are
            # indistinguishable from that 14% is not one we can audit.
            #
            # The WHOLE DefNode is scanned, not just the body: `super` below
            # descends into `parameters` too, so a call in an optional
            # parameter's default is ALREADY a recorded edge today.
            @usage_by_node.merge!(UsageWalker.classify(node, seed: :unknown_def_tail))
            super
          ensure
            @method_stack.pop
            @param_stack.pop
          end

          def visit_call_node(node)
            # Grape handler context (W2 — the 277→0 fix). A Grape endpoint
            # verb-block has no DefNode, so without this its body calls would be
            # attributed to no caller and dropped. Open a synthetic method scope
            # for the block: push the SAME endpoint FQ DefinitionPass minted (F5
            # parity — identical per-(class,verb) source-order ordinal), walk the
            # block body so its calls record through the existing R2/R3/R4 tiers
            # via the generic path below, then pop. Returns early (the verb call
            # itself is the endpoint declaration, not an edge).
            if @grape_stack.last && GrapeDsl.endpoint_verb_call?(node)
              class_fq = @grape_stack.last
              verb     = node.name.to_s
              ordinal  = @verb_ordinals[[class_fq, verb]]
              @verb_ordinals[[class_fq, verb]] += 1

              @method_stack.push(GrapeDsl.endpoint_fq(class_fq, verb, ordinal))
              # A Grape verb-block is a fresh method scope (L1): reset locals.
              reset_locals!
              # v0.13-usage (C3): second of the THREE scope sites. Seeded
              # :effect — the framework calls the verb for its declaration side
              # effect and discards the value; the handler block's own tail is
              # then :unknown by the block rule, exactly as it would be
              # anywhere else. The verb call itself is never recorded (early
              # return below), so its own class is irrelevant.
              @usage_by_node.merge!(UsageWalker.classify(node, seed: :effect))
              begin
                super # walk the handler block body; its calls record as edges
              ensure
                @method_stack.pop
              end
              return
            end

            # Rake task-handler context (v0.10 W2-B — mirror of the Grape
            # branch above). A `task NAME do ... end` block has no DefNode,
            # so without this its body calls would be attributed to no caller
            # and dropped. Open a synthetic method scope for the block: push
            # the SAME task FQ DefinitionPass minted (F5 parity — identical
            # (namespace, name) source-order ordinal), walk the block body so
            # its calls record through the existing resolver tiers, then pop.
            # A `namespace :x do` wraps `super` maintaining the same lexical
            # namespace path Pass 1 saw. Both branches return early (the
            # task/namespace call itself is a declaration, not an edge).
            if rake_file? && RootDsl::RakeDsl.namespace_call?(node)
              @rake_stack.push(RootDsl::RakeDsl.namespace_name(node))
              begin
                super
              ensure
                @rake_stack.pop
              end
              return
            end

            if rake_file? && RootDsl::RakeDsl.task_call?(node)
              name    = RootDsl::RakeDsl.task_name(node)
              key     = [@rake_stack.join(":"), name]
              ordinal = @task_ordinals[key]
              @task_ordinals[key] += 1

              @method_stack.push(RootDsl::RakeDsl.rake_fq(@rake_stack, name, ordinal))
              # A task block is a fresh method scope (L1): reset locals.
              reset_locals!
              # v0.13-usage (C3): third of the THREE scope sites — the mirror
              # of the Grape branch above, same seed and same reason. Omitting
              # it would leave every call site inside a rake task body
              # unclassified (counted as :walker_miss, never guessed).
              @usage_by_node.merge!(UsageWalker.classify(node, seed: :effect))
              begin
                super # walk the task block body; its calls record as edges
              ensure
                @method_stack.pop
              end
              return
            end

            from_fq = @method_stack.last
            # Only attribute calls that occur inside a known method body; calls at
            # class body / top level are not edges from a node (no caller node).
            if from_fq
              ctx = RubyResolver::CallContext.new(
                name:            node.name,
                receiver:        node.receiver,
                enclosing_class: current_namespace.empty? ? nil : current_namespace,
                table:           @table,
                node:            node,
                type_scope:      current_type_scope,
                locals:          @locals
              )
              resolution = @resolver.resolve(ctx)
              # configurator W4 (C13): UNCONDITIONAL delegation, no branch. The
              # "is this unresolved" predicate and the shape classification both
              # belong to the tally; this pass only supplies the pair.
              @acc.receiver_shapes.observe(ctx, resolution)
              ask_for_type(ctx, resolution)
              if ctx.enclosing_class
                form = if ReceiverShape.self?(node.receiver) then "#"
                       elsif ReceiverShape.self_class?(node.receiver) then "."
                       end
                @acc.add_self_site(from_fq, node, node.name.to_s, form) if form
              end
              # v0.13-usage (C3): O(1) read of the pre-scan's result. A plain
              # [] on a plain Hash — a miss is nil and is TALLIED in #record,
              # never defaulted to a class.
              record(resolution, from_fq, node, usage: @usage_by_node[node.node_id])
              observe_arguments(resolution, node)
            else
              # A call outside any method body is never an edge, so whatever
              # it calls has a caller we cannot type.
              @evidence&.unseen_caller(node.name.to_s)
            end
            remember_block_elements(node)
            super
          end

          # L1 write-node collectors. Each records an exact `Const.new`
          # assignment into the appropriate type map, then calls super so the
          # normal walk (and any nested call sites) proceeds. Pure type-state
          # collectors — they MUST NOT touch BranchCounter (Pass 1 only). They
          # run during the resolving walk to keep @local_types current within a
          # def; the class-scoped ivar map is built by the pre-scan.
          def visit_local_variable_write_node(node)
            assign_local(node.name.to_s, node.value)
            super
          end

          # Writes no rule reads the value of: the variable becomes unknown.
          def visit_local_variable_or_write_node(node)
            forget_local(node.name.to_s)
            super
          end

          def visit_local_variable_and_write_node(node)
            forget_local(node.name.to_s)
            super
          end

          def visit_local_variable_operator_write_node(node)
            forget_local(node.name.to_s)
            super
          end

          # `a, b = ...`, `rescue => e`, `for x in ...`
          def visit_local_variable_target_node(node)
            forget_local(node.name.to_s)
            super
          end

          # A block's parameters and its own locals are new variables.
          def visit_block_node(node)
            in_block_scope(node) do
              @block_seeds.delete(node)&.each { |name, type| @locals.seed(name, type) }
              super
            end
          end

          def visit_lambda_node(node)
            in_block_scope(node) { super }
          end

          def visit_instance_variable_write_node(node)
            record_ivar_type(node.name.to_s, const_new_fq(node.value))
            super
          end

          def visit_instance_variable_or_write_node(node)
            # `@x ||= Const.new` — OrWrite node (P1), the memoize idiom.
            record_ivar_type(node.name.to_s, const_new_fq(node.value))
            super
          end

          private

          def record(resolution, from_fq, node, usage: nil)
            # v0.13-usage (C3) — THE DECLARED GAP, COUNTED. A site that reached
            # here with no pre-scan entry is a walker coverage hole: the edge is
            # recorded exactly as before, the usage is left ABSENT, and the miss
            # is tallied by reason rather than defaulted to a class.
            @acc.tally_usage_unmapped(:walker_miss) if usage.nil?
            # v0.10 W1-D coverage tallies (L21): denominator = every call site
            # that reached the pass inside a known method body (from_fq
            # guaranteed non-nil by the caller); numerator = call sites the
            # MetaSendProbe rewrote to a direct edge. Diagnostics-only.
            @acc.tally_call_site
            @acc.tally_meta_resolved if resolution.provenance == :meta_send
            # Provenance tally is orthogonal to action dispatch: a probe-resolved
            # call is counted by probe name regardless of whether it emitted a
            # method edge or a db_op. Base-tier resolutions have provenance == nil
            # and are NOT tallied. Diagnostics-only — never reaches graph.yml.
            @acc.tally_probe_edge(resolution.provenance) if resolution.provenance
            case resolution.action
            when :drop
              # operator: nothing.
            when :metaprogramming
              @acc.flag_metaprogramming(from_fq, node.name.to_s, node.location.start_line)
            when :edge
              # configurator W3 (C8) — THE A10 QUEUE FORK, DECLARED AND COUNTED.
              # An in-tree enqueue is RECOVERED as a real edge by the
              # DispatchProbe, so it mints no sink and there is no node for a
              # crossing role to ride. The edge is untouched; we only record
              # that the tag could not attach. The probe name is read from its
              # producer, never re-typed.
              if resolution.provenance == Probes::DispatchProbe.probe_name
                @acc.tally_cco_role_unattachable(:queue_dispatch_in_tree)
              end
              @acc.add_method_edge(from_fq, resolution.target_fq, usage: usage, site: node,
                                                                  evidence: resolution.evidence)
              # A subclass override may run instead: one edge per method, all
              # on the same call site, so the caller's flow sees a choice.
              Array(resolution.overrides).each do |override_fq|
                @acc.add_method_edge(from_fq, override_fq, usage: usage, site: node, evidence: resolution.evidence)
              end
            when :external
              if resolution.kind == "db_op"
                # L3: a db_op is a plain COST-1 terminal — no sink spec derived.
                # W3 (C6): the ORM verb's INERT role rides along.
                @acc.add_db_op_edge(from_fq, resolution.target_fq, enclosing_class_fq,
                                    cco_role: resolution.cco_role, usage: usage, site: node,
                                    evidence: resolution.evidence)
              else
                # v0.10 W2-C: carry the EgressProbe's category (nil for the
                # generic R9 fallthrough) and tally it (nil → :generic, CR-3).
                # v0.11 E1: also carry the probe's normalized target constant.
                # v0.17 W3 (C7): the per-call-site role rides too; the sink's
                # value is AGGREGATED later (EgressRoleAggregate).
                @acc.add_external_edge(from_fq, category: resolution.egress_category,
                                                target: resolution.target_fq,
                                                cco_role: resolution.cco_role,
                                                name: node.name.to_s,
                                                usage: usage, site: node)
                @acc.tally_egress(resolution.egress_category)
              end
            end
          end

          def enclosing_class_fq
            current_namespace.empty? ? nil : current_namespace
          end

          def rake_file?
            RootDsl::RakeDsl.rake_file?(@rel_file)
          end

          # --- L1 type-scope helpers ------------------------------------------

          # The const FQ when `value_node` is EXACTLY `Const.new` /
          # `Const::Path.new` (a CallNode named :new whose receiver is a
          # ConstantReadNode/ConstantPathNode), else nil. The strict gate that
          # keeps L1 conservative: `Foo.build` (name :build) and any non-const
          # receiver decline. Shared by the write collectors and the pre-scan.
          def const_new_fq(value_node)
            return nil unless ReceiverShape.constructor_chain?(value_node)

            ReceiverShape.constructor_constant_fq(value_node)
          end

          # A fresh method scope (def, Grape verb block, rake task): no locals.
          def reset_locals!
            @local_types = {}
            @locals.reset!
          end

          # `name = value`. The value is typed BEFORE the write, so
          # `x = x.next` reads the old x. LocalScope decides whether the
          # variable keeps a type; the older `Const.new` scope follows it, so a
          # variable assigned both ways is unknown in both.
          def assign_local(name, value)
            @locals.assign(name, value_type(value), value: value)
            fq = const_new_fq(value)
            record_local_type(name, fq && @locals.known?(name) ? fq : nil)
          end

          # What a value expression is, when this method's code proves it.
          def value_type(value)
            fq = const_new_fq(value)
            if fq
              ReceiverTyping::ReceiverType.new(fq: fq, lookup: :declared_instance, via: :typed, exact: true)
            else
              @resolver.type_of_value(value_context(value))
            end
          end

          # Typed BEFORE the walk enters the receiver and arguments, with the
          # locals as they are at the call.
          def remember_block_elements(node)
            return unless node.block.is_a?(Prism::BlockNode)

            seeds = @block_elements.seeds(node)
            @block_seeds[node.block] = seeds unless seeds.empty?
          end

          # An unresolved call: note which unknown type stands in its way.
          def ask_for_type(ctx, resolution)
            return unless resolution.tier == RubyResolver::UNRESOLVED_TIER

            params = (@param_stack.last || []) - @block_names.flatten
            @acc.type_questions.observe(ctx, def_fq: @param_stack.empty? ? nil : @method_stack.last,
                                             def_params: params,
                                             resolve: ->(inner) { @resolver.resolve(inner) },
                                             type_of: ->(c) { @resolver.type_of_value(c) })
          end

          # The method's parameters, typed by what its callers proved.
          #
          # A parameter no caller proves may still have a recorded type
          # (TypeRecords), valid while the method's source is unchanged.
          def enter_parameters(fq, params)
            @evidence&.define(fq, params)
            proven = @parameter_types.fetch(fq, {})
            proven.each { |name, type| @locals.seed(name, type) }
            seed_recorded_parameters(fq, params, proven)
          end

          def seed_recorded_parameters(fq, params, proven)
            return if @records.nil? || @records.empty? || params.nil?

            digest = @table.methods[fq]&.source_digest or return
            ReceiverTyping::ParameterSignature.of(params).names.each do |name|
              next if proven.key?(name)

              record = @records.param(fq, name, digest: digest)
              @locals.seed(name, ReceiverTyping::ReceiverType.recorded(record, via: :recorded_type)) if record
            end
          end

          # What this call passes, for the next round's parameter types. Only
          # a call that runs a method of its own name says which argument is
          # which; a probe's edge (`perform_async` -> `perform`) does not.
          def observe_arguments(resolution, node)
            return unless @evidence

            name = node.name.to_s
            case resolution.action
            when :edge
              targets = [resolution.target_fq, *Array(resolution.overrides)]
              if resolution.provenance.nil? && targets.all? { |fq| fq.split(/[#.]/).last == name }
                @evidence.call(targets, ReceiverTyping::CallArguments.of(node) { |arg| value_type(arg) })
              else
                @evidence.opaque_call(targets)
              end
            when :drop then nil
            else @evidence.unseen_caller(name)
            end
          end

          def forget_local(name)
            @locals.forget(name)
            @local_types.delete(name)
          end

          def value_context(value)
            RubyResolver::CallContext.new(
              name: nil, receiver: value, node: value, table: @table,
              enclosing_class: current_namespace.empty? ? nil : current_namespace,
              type_scope: current_type_scope, locals: @locals
            )
          end

          # Inside the block its own variables hide the method's; after it,
          # the method's are back as they were and the block's are gone.
          def in_block_scope(node)
            names = node.locals.map(&:to_s)
            return yield if names.empty?

            @block_names.push(names)
            saved = names.each_with_object({}) { |n, acc| acc[n] = @local_types.delete(n) if @local_types.key?(n) }
            begin
              @locals.shadow(names) { yield }
            ensure
              @block_names.pop
              names.each { |n| @local_types.delete(n) }
              @local_types.merge!(saved)
            end
          end

          # Record a local var's tracked type. Conditional-reassignment guard:
          # if the name is already tracked with a DIFFERENT const, drop it to
          # unknown (decline) rather than guess. A non-`Const.new` RHS (fq nil)
          # also clears any prior tracking for that name (reassigned away).
          def record_local_type(name, fq)
            if fq.nil?
              @local_types.delete(name)
            elsif @local_types.key?(name) && @local_types[name] != fq
              @local_types.delete(name)
            else
              @local_types[name] = fq
            end
          end

          # Record a class-scoped ivar's tracked type (current class). Same
          # conflict-decline discipline as locals.
          def record_ivar_type(name, fq)
            scope = @ivar_types[current_namespace]
            if fq.nil?
              scope.delete(name)
            elsif scope.key?(name) && scope[name] != fq
              scope.delete(name)
            else
              scope[name] = fq
            end
          end

          # The read-only merged view handed to R4.5 via ctx.type_scope: the
          # current method's locals OVERLAID on this class's ivar + accessor
          # maps. nil when nothing is tracked (degenerate: R4.5 declines for all
          # receivers → existing R9 <external>, never a fabricated edge).
          def current_type_scope
            cls    = current_namespace
            merged = {}
            merged.merge!(@accessor_returns[cls]) if @accessor_returns.key?(cls)
            merged.merge!(@ivar_types[cls])       if @ivar_types.key?(cls)
            merged.merge!(@local_types)
            merged.empty? ? nil : merged
          end

          # TWO-SUB-PASS pre-scan: collect ivar + memoized-accessor-return types
          # across the WHOLE class body before the resolving walk. Uses a
          # dedicated visitor so it never disturbs @method_stack / @namespace /
          # BranchCounter — it only populates @ivar_types[class_fq] and
          # @accessor_returns[class_fq].
          def prescan_class_types(class_node, class_fq)
            scanner = ClassTypeScanner.new(
              @ivar_types[class_fq], @accessor_returns[class_fq], method(:const_new_fq)
            )
            class_node.body&.accept(scanner)
          end

          def push_namespace(name)
            @namespace.push(name)
            yield
          ensure
            @namespace.pop
          end

          def current_namespace
            @namespace.join("::")
          end
        end
      end
    end
  end
end
