# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # The proven types of a method's local variables, from what each one
          # was assigned: `customer = order.customer` makes `customer` whatever
          # the typer proves `order.customer` is.
          #
          # Read in source order, the way the resolving walk meets the code,
          # and kept conservative where that order is not the run order: a
          # variable has a type only while EVERY assignment to it so far proved
          # that same type. Two arms of an `if` that prove different types, or
          # one that proves nothing, leave it unknown for the rest of the
          # method. A block's own variables (its parameters and the locals it
          # declares) are separate variables: inside the block they hide the
          # method's variables of the same name, and they vanish when it ends.
          class LocalScope
            UNKNOWN = :unknown

            def initialize
              @state = {}
              @sources = {}
            end

            # The one expression a variable was assigned, while it has been
            # assigned exactly once: what to ask about when its type is unknown.
            # nil for a parameter, or a variable written more than once.
            # @return [Prism::Node, nil]
            def source(name)
              s = @sources[name]
              s == UNKNOWN ? nil : s
            end

            # @return [ReceiverType, nil]
            def [](name)
              t = @state[name]
              t == UNKNOWN ? nil : t
            end

            # @return [Boolean] false once the variable is unknown
            def known?(name)
              !self[name].nil?
            end

            # @param type [ReceiverType, nil] nil: the value proves nothing
            # @param value [Prism::Node, nil] the assigned expression
            def assign(name, type, value: nil)
              @sources[name] = @sources.key?(name) || value.nil? ? UNKNOWN : value
              prior = @state[name]
              @state[name] =
                if type.nil? || prior == UNKNOWN || (prior && !same?(prior, type)) then UNKNOWN
                elsif prior then weaker_of(prior, type)
                else as_local(type)
                end
            end

            # A parameter's type, proven by its callers, set on method entry.
            def seed(name, type)
              @state[name] = type
              @sources.delete(name)
            end

            # Written some way no rule reads (`a, b = ...`, `x += 1`, `rescue => x`).
            def forget(name)
              @state[name] = UNKNOWN
              @sources[name] = UNKNOWN
            end

            def reset!
              @state = {}
              @sources = {}
            end

            # Runs the block with `names` as fresh variables, then restores the
            # method's variables of those names as they were.
            def shadow(names)
              saved = [@state, @sources].map { |map| take(map, names) }
              yield
            ensure
              [@state, @sources].zip(saved || []) do |map, kept|
                names.each { |n| map.delete(n) }
                map.merge!(kept) if kept
              end
            end

            private

            def take(map, names)
              names.each_with_object({}) { |n, acc| acc[n] = map.delete(n) if map.key?(n) }
            end

            def same?(a, b)
              a.fq == b.fq && a.lookup == b.lookup
            end

            def as_local(type)
              ReceiverType.new(fq: type.fq, lookup: type.lookup, via: :assigned_local,
                               exact: type.exact, self_bound: type.self_bound, evidence: type.evidence)
            end

            def weaker_of(prior, type)
              evidence = Evidence.weakest(prior.evidence, type.evidence)
              evidence == prior.evidence ? prior : prior.dup.tap { |t| t.evidence = evidence }
            end
          end
        end
      end
    end
  end
end
