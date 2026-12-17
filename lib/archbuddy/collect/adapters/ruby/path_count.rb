# frozen_string_literal: true

require "prism"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # `branches` b(n): the number of distinct USE CASES that flow through one
        # method body — every way execution can enter it and leave it.
        #
        #   alternatives ADD       if/elsif/else, case/when, case/in: one use case per
        #                          arm, and a missing else is the fall-through arm.
        #                          A 20-arm `elsif` chain and a 20-arm `case` are both 21.
        #   sequences MULTIPLY     two independent `if`s in a row are 2 x 2 = 4: every
        #                          combination is a separate case the body must handle.
        #   exits STOP MULTIPLYING an arm that returns or raises is finished; it does not
        #                          combine with the code after it. Three guard clauses
        #                          and a body are 4, not 8.
        #
        # Idioms (`&&`/`||`, `&.`, `||=`, `rescue` modifiers and clauses, pattern
        # predicates) are not use cases: they add nothing, but a business decision
        # nested inside one still counts. Walks only the given body; a nested `def`
        # is its own method.
        #
        # CALLS ARE SLOTS. `expr` keeps the body's structure with every call left
        # open, so the engine can put each callee's own count into the arm that
        # makes the call — a callee reached from one arm of a 21-arm `case` is
        # charged to that arm, not to all 21. `count` fills every slot with 1,
        # which is the method's own use cases. Parts with no call fold to plain
        # numbers, so an expression stays as small as the body's call structure.
        class PathCount
          # cont: paths that fall through to the next statement. exit: paths that left
          # the method (return, raise). jump: paths that left the enclosing block or
          # loop iteration (next, break) — they rejoin the flow at that boundary.
          Flow = Struct.new(:cont, :exit, :jump) do
            def total = cont + exit + jump
          end

          STRAIGHT = Flow.new(1, 0, 0).freeze
          EXIT_CALLS = %i[raise fail].freeze
          IDIOMS = [
            Prism::AndNode, Prism::OrNode, Prism::RescueModifierNode,
            Prism::MatchPredicateNode, Prism::MatchRequiredNode
          ].freeze

          # An operation the slots keep open: op is one of OPS, args are Flows or
          # Syms; a :call carries its call site (a Prism node) as its only arg.
          Sym = Struct.new(:op, :args)
          OPS = %i[seq alt rejoin skip idiom exit jump scale call].freeze

          def self.count(body)
            body.nil? ? 1 : evaluate(expr(body)).total
          end

          # The body as an expression whose :call slots hold their Prism call nodes.
          def self.expr(body)
            body.nil? ? STRAIGHT : new.flow(body)
          end

          # Fold an expression to a Flow; the block gives a slot's value (default 1).
          def self.evaluate(x, &value)
            rebuild(x) { |site| Flow.new(value ? value.call(site) : 1, 0, 0) }
          end

          # Re-apply the algebra with each slot replaced by the block's result (a
          # Flow, a Sym, or nil for "no callee": 1). Everything that no longer holds
          # a slot folds back to a number.
          def self.rebuild(x, alg = new, &slot)
            return x if x.is_a?(Flow)

            if x.op == :call
              r = slot.call(x.args.first)
              return r.nil? ? STRAIGHT : r
            end
            alg.apply(x.op, x.args.map { |a| rebuild(a, alg, &slot) })
          end

          # The wire form the engine reads: ["k", cont, exit, jump] for a number,
          # [op, *args] for an operation, ["call", id] for a slot.
          def self.to_wire(x)
            return ["k", x.cont, x.exit, x.jump] if x.is_a?(Flow)
            return ["call", x.args.first] if x.op == :call

            [x.op.to_s, *x.args.map { |a| to_wire(a) }]
          end

          def apply(op, args)
            case op
            when :seq then args.reduce(STRAIGHT) { |acc, a| compose(acc, a) }
            when :alt then alt(args)
            when :rejoin then rejoin(args.first)
            when :skip then skip(args.first)
            when :idiom then to_cont(args.first)
            when :exit, :jump then leave(args.first, op)
            when :scale then scale(args.first, args.drop(1))
            else raise ArgumentError, "unknown op #{op}"
            end
          end

          def flow(node)
            case node
            when nil, Prism::DefNode then STRAIGHT
            when Prism::IfNode then branch(node.predicate, [node.statements, node.subsequent])
            when Prism::UnlessNode then branch(node.predicate, [node.statements, node.else_clause])
            when Prism::ElseNode then flow(node.statements)
            when Prism::CaseNode, Prism::CaseMatchNode
              branch(node.predicate, node.conditions.map(&:statements) + [node.else_clause])
            when Prism::WhileNode, Prism::UntilNode then loop_flow([node.predicate], node.statements)
            when Prism::ForNode then loop_flow([node.collection], node.statements)
            when Prism::BlockNode then rejoin(flow(node.body))
            when Prism::LambdaNode then to_cont(flow(node.body))
            when Prism::ReturnNode then leave(sequence(node.compact_child_nodes), :exit)
            when Prism::NextNode, Prism::BreakNode then leave(sequence(node.compact_child_nodes), :jump)
            when Prism::BeginNode then begin_flow(node)
            when Prism::CallNode then call_flow(node)
            when *IDIOMS then idiom(node.compact_child_nodes)
            else sequence(node.compact_child_nodes)
            end
          end

          private

          def sym?(x) = x.is_a?(Sym)

          # The predicate runs first, then exactly one arm. A nil arm is the
          # fall-through (no else): one path that does nothing.
          def branch(predicate, arms)
            compose(flow(predicate), alt(arms.map { |arm| arm.nil? ? STRAIGHT : flow(arm) }))
          end

          def alt(flows)
            return Sym.new(:alt, flows) if flows.any? { sym?(_1) }

            Flow.new(flows.sum(&:cont), flows.sum(&:exit), flows.sum(&:jump))
          end

          # A loop either runs its body or skips it; next/break end an iteration,
          # not the method.
          def loop_flow(heads, body)
            compose(sequence(heads), skip(rejoin(flow(body))))
          end

          def skip(inner)
            return Sym.new(:skip, [inner]) if sym?(inner)

            Flow.new(inner.cont + 1, inner.exit, inner.jump)
          end

          # `rescue`/`ensure` bodies are idioms: their nested decisions still count.
          def begin_flow(node)
            main = sequence([node.statements, node.else_clause])
            factors = rescue_bodies(node.rescue_clause).map { |body| idiom([body]) }
            factors << idiom([node.ensure_clause]) unless node.ensure_clause.nil?
            scale(main, factors)
          end

          def scale(main, factors)
            return Sym.new(:scale, [main, *factors]) if sym?(main) || factors.any? { sym?(_1) }

            f = factors.reduce(1) { |acc, x| acc * x.cont }
            Flow.new(main.cont * f, main.exit * f, main.jump * f)
          end

          def rescue_bodies(clause)
            bodies = []
            while clause
              bodies << clause.statements
              clause = clause.subsequent
            end
            bodies
          end

          # The call's receiver, arguments and block run first, then the callee —
          # a slot. `raise`/`fail` end the method instead.
          def call_flow(node)
            parts = sequence(node.compact_child_nodes)
            return leave(parts, :exit) if node.receiver.nil? && EXIT_CALLS.include?(node.name)

            compose(parts, Sym.new(:call, [node]))
          end

          # An idiom adds no use case of its own and never ends the method.
          def idiom(children)
            to_cont(sequence(children))
          end

          def to_cont(inner)
            return Sym.new(:idiom, [inner]) if sym?(inner)

            Flow.new(inner.total, 0, 0)
          end

          def sequence(nodes)
            nodes.compact.reduce(STRAIGHT) { |acc, child| compose(acc, flow(child)) }
          end

          # Only paths that fall through reach the next statement. Sequences stay
          # flat, and neighbouring numbers fold together.
          def compose(first, second)
            return second if first == STRAIGHT
            return first if second == STRAIGHT
            return Sym.new(:seq, seq_args(first) + seq_args(second)) if sym?(first) || sym?(second)

            Flow.new(
              first.cont * second.cont,
              first.exit + (first.cont * second.exit),
              first.jump + (first.cont * second.jump)
            )
          end

          def seq_args(x)
            sym?(x) && x.op == :seq ? x.args : [x]
          end

          def leave(parts, kind)
            return Sym.new(kind, [parts]) if sym?(parts)

            kind == :exit ? Flow.new(0, parts.total, 0) : Flow.new(0, 0, parts.total)
          end

          # At a block or loop boundary, next/break rejoin the flow after it.
          def rejoin(inner)
            return Sym.new(:rejoin, [inner]) if sym?(inner)

            Flow.new(inner.cont + inner.jump, inner.exit, 0)
          end
        end
      end
    end
  end
end
