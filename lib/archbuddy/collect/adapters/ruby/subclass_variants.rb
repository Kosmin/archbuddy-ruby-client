# frozen_string_literal: true

require_relative "../../raw"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # ONE METHOD, A DIFFERENT BODY PER SUBCLASS.
        #
        # `Notice#deliver` calls `title`, `body` and `url` on `self`. Thirty
        # subclasses override them, and which overrides run depends on which
        # subclass `self` is — the SAME one for every call in the body. So the
        # method has one body per subclass, and running it is running exactly
        # one of them:
        #
        #   deliver  =  deliver as Notice  |  deliver as Reminder  |  ...
        #
        # Treating each call as its own choice of subclass instead counts mixes
        # that cannot run (Reminder's `title` with Invoice's `body`), and the
        # count multiplies with every call.
        #
        # The binding carries through nested calls: in `deliver as Reminder`, a
        # `self` call to an inherited helper runs `helper as Reminder`.
        #
        # `self.class.layout` reads the same object's class, so it binds
        # the same way, to the subclass's class method.
        #
        # Bodies that bind every call the same way are ONE body: a subclass that
        # overrides nothing the method calls adds nothing to verify. A method
        # with one body keeps its node; with several, each body gets a node and
        # the method's own node becomes the choice between them.
        module SubclassVariants
          # A method with more distinct bodies than this keeps only its own
          # class's body, as before this existed. It stops a generic name on a
          # root class from fanning out across every model in the application.
          # Measured on a large service, the widest real template family has 57
          # distinct bodies (of 98 subclasses), and no method reaches 100.
          MAX_BODIES = 100

          # `binds`: { call site => [target, ...] }, where a target is a node key
          # or [:variant, method fq, body index] until the Materializer names it.
          Body = Struct.new(:self_class, :binds)
          Bodies = Struct.new(:list, :index) # index: { self class => body index }

          # @return [Materializer::Result]
          def self.build(table:, self_sites:, slot_targets:, key_for_fq:, nodes:, edges:, site_usage:)
            binder = Binder.new(table: table, self_sites: self_sites,
                                slot_targets: slot_targets, key_for_fq: key_for_fq)
            Materializer.new(table: table, binder: binder, key_for_fq: key_for_fq,
                             slot_targets: slot_targets, nodes: nodes, edges: edges,
                             site_usage: site_usage).run
          end

          # Which body runs when `self` is a given class.
          class Binder
            IN_PROGRESS = Object.new.freeze

            def initialize(table:, self_sites:, slot_targets:, key_for_fq:)
              @table = table
              @self_sites = self_sites
              @slot_targets = slot_targets
              @key_for_fq = key_for_fq
              @fq_for_key = key_for_fq.invert
              @memo = {}
            end

            # Every method whose calls on `self` bind differently from what the
            # resolver chose, in the order the resolution pass met them.
            # @return [Array<[String, Bodies]>]
            def specialised
              @self_sites.keys.filter_map do |fq|
                bodies = bodies_of(fq)
                [fq, bodies] if bodies && changes_anything?(bodies)
              end
            end

            # @return [Bodies, nil] nil when the method cannot vary by subclass
            def bodies_of(fq)
              return @memo[fq] if @memo.key?(fq)

              @memo[fq] = IN_PROGRESS
              @memo[fq] = compute(fq)
            end

            private

            def compute(fq)
              m = @table.methods[fq]
              return nil if m.nil? || m.singleton || m.flow.nil? || m.owner_fq.nil?

              key = @key_for_fq[fq]
              sites = @self_sites.fetch(fq, []).select { |site, *| @slot_targets[site]&.first == key }
              return nil if sites.empty?

              owner = m.owner_fq
              classes = [owner] + @table.descendants(owner).reject { |x| override_below(x, owner, m.name, "#") }

              list = []
              index = {}
              by_binds = {}
              classes.each do |x|
                binds = {}.compare_by_identity
                sites.each { |site, name, form| binds[site] = bind(site, name, form, x, owner) }
                index[x] = by_binds[binds.values] ||= (list << Body.new(x, binds)).size - 1
              end
              # Past the cap: the class's own body alone, as before.
              return Bodies.new([list.first], { owner => 0 }) if list.size > MAX_BODIES

              Bodies.new(list, index)
            end

            # The targets of one `self` (or `self.class`) call when `self` is
            # `x`. An override between `x` and the method's class wins;
            # otherwise the resolver's target stands. Either way an in-app
            # method with its own bodies is entered as the body for `x`.
            def bind(site, name, form, x, owner)
              base = @slot_targets[site].last
              target = (override_below(x, owner, name, form) unless x == owner)
              target ||= @fq_for_key[base.first] if base.one?
              return base unless target && @table.methods[target]

              [ref_for(target, x)]
            end

            def ref_for(fq, x)
              bodies = @memo[fq].equal?(IN_PROGRESS) ? nil : bodies_of(fq)
              i = bodies && bodies.list.size > 1 && bodies.index[x]
              i ? [:variant, fq, i] : @key_for_fq[fq]
            end

            # The method `name` as defined by `x` or a class between `x` and
            # `owner` (exclusive), or a module one of them includes. `form` is
            # "#" for an instance method, "." for a class method.
            def override_below(x, owner, name, form)
              seen = {}
              c = x
              while c && c != owner && !seen[c]
                seen[c] = true
                own = "#{c}#{form}#{name}"
                return own if @table.method?(own)

                (form == "#" ? @table.classes[c]&.mixins || [] : []).reverse_each do |mixin|
                  hit = "#{mixin}##{name}"
                  return hit if @table.method?(hit)
                end
                c = @table.hierarchy.parent(c)
              end
              nil
            end

            def changes_anything?(bodies)
              bodies.list.size > 1 ||
                bodies.list.first.binds.any? { |site, targets| targets != @slot_targets[site].last }
            end
          end

          # Turns bodies into graph parts: a node per body, its edges, and the
          # call-site targets its flow is built from.
          class Materializer
            # site_targets: { node key => { site => [key, ...] } } for every node
            #               whose flow differs from the resolver's targets.
            # flow_source:  { node key => MethodEntry } for the body nodes.
            # choices:      { method node key => [body node key, ...] }
            # body_for: [method fq, self class] -> the body node that runs for
            # that class, for methods with several bodies (ClassGroups).
            Result = Struct.new(:nodes, :edges, :site_targets, :flow_source, :choices, :body_for,
                                keyword_init: true)

            def initialize(table:, binder:, key_for_fq:, slot_targets:, nodes:, edges:, site_usage:)
              @table = table
              @binder = binder
              @key_for_fq = key_for_fq
              @slot_targets = slot_targets
              @nodes = nodes
              @edges = edges
              @site_usage = site_usage
            end

            def run
              specialised = @binder.specialised
              by_key = @nodes.to_h { |n| [n.real_key, n] }
              body_keys = mint_body_nodes(specialised, by_key)

              site_targets = {}
              flow_source = {}
              choices = {}
              body_for = {}
              rebound = {} # node key => [method fq, binds]
              specialised.each do |fq, bodies|
                key = @key_for_fq[fq]
                if bodies.list.size == 1
                  rebound[key] = [fq, bodies.list.first.binds]
                else
                  choices[key] = bodies.list.each_index.map { |i| body_keys[[fq, i]] }
                  bodies.index.each { |x, i| body_for[[fq, x]] = body_keys[[fq, i]] }
                  bodies.list.each_with_index do |body, i|
                    rebound[body_keys[[fq, i]]] = [fq, body.binds]
                    flow_source[body_keys[[fq, i]]] = @table.methods[fq]
                  end
                end
              end
              rebound.each do |key, (_, binds)|
                named = site_targets[key] = {}.compare_by_identity
                binds.each { |site, ts| named[site] = ts.map { |t| name(t, body_keys) } }
              end

              Result.new(nodes: @nodes, edges: rewire(rebound, site_targets, choices),
                         site_targets: site_targets, flow_source: flow_source, choices: choices,
                         body_for: body_for)
            end

            private

            def name(target, body_keys)
              target.is_a?(Array) ? body_keys.fetch([target[1], target[2]]) : target
            end

            # One node per body, on the method's file and line, named for the
            # class `self` is in it.
            def mint_body_nodes(specialised, by_key)
              keys = {}
              specialised.each do |fq, bodies|
                next if bodies.list.size == 1

                base = by_key[@key_for_fq[fq]]
                bodies.list.each_with_index do |body, i|
                  cls = @table.class_for(body.self_class)
                  node = Raw::RawNode.new(
                    rel_file: base.rel_file, line: base.line,
                    symbol: "#{fq} [self: #{body.self_class}]", kind: "function",
                    class_rel_file: cls&.rel_file, class_line: cls&.line, class_symbol: cls&.fq_name,
                    branches: base.branches, decisions: base.decisions,
                    outcome_arity: base.outcome_arity, escapes: base.escapes
                  )
                  @nodes << node
                  keys[[fq, i]] = node.real_key
                end
              end
              keys
            end

            # A body node calls what its method calls, except where a `self`
            # call binds elsewhere. A method with several bodies calls only them.
            def rewire(rebound, site_targets, choices)
              out = @edges.group_by(&:from_key)
              kept = @edges.reject { |e| rebound.key?(e.from_key) || choices.key?(e.from_key) }
              added = rebound.flat_map do |key, (fq, _)|
                moved_edges(key, out.fetch(@key_for_fq[fq], []), site_targets[key])
              end
              chosen = choices.flat_map do |key, body_keys|
                body_keys.map { |b| Raw::RawEdge.new(from_key: key, to_key: b, calls: 1) }
              end
              kept + added + chosen
            end

            def moved_edges(key, base_edges, targets)
              # A rebound `self` call is proven from source, so a target it adds
              # to is proven; the method's other edges keep their evidence.
              tally = base_edges.to_h { |e| [e.to_key, [e.calls, e.usage&.dup, e.evidence]] }
              targets.each do |site, now|
                was = @slot_targets[site].last
                next if was == now

                usage = @site_usage[site]
                was.each { |to| shift(tally, to, usage, -1) }
                now.each { |to| shift(tally, to, usage, +1) }
              end
              tally.filter_map do |to, (calls, usage, evidence)|
                next if calls <= 0

                Raw::RawEdge.new(from_key: key, to_key: to, calls: calls,
                                 usage: usage&.reject { |_, n| n <= 0 }&.then { |u| u.empty? ? nil : u },
                                 evidence: evidence)
              end
            end

            def shift(tally, to, usage, by)
              entry = tally[to] ||= [0, nil, nil]
              entry[0] += by
              entry[2] = nil if by.positive?
              return unless usage

              entry[1] ||= Hash.new(0)
              entry[1][usage] = entry[1].fetch(usage, 0) + by
            end
          end
        end
      end
    end
  end
end
