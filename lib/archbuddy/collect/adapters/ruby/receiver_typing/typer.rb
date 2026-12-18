# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # "What class is this call's receiver?" — asked of every strategy in
          # order, and the ONLY place strategies are listed or composed.
          #
          # Each strategy proves a type for one receiver shape or declines with
          # nil; none of them calls another. A new way of knowing a type is one
          # new file under strategies/ and one line in #default.
          #
          # The order matters only where two strategies can type the same
          # receiver shape, and then it is the order of evidence strength:
          # parsed source before an ORM vocabulary walk before declared local
          # types before a runtime observation.
          class Typer
            # @param table [SymbolTable]
            # @param traced_types [#return_type_at, nil] nil when no trace ran
            def self.default(table:, traced_types: nil)
              strategies = [
                Strategies::EnclosingClass.new,
                Strategies::ConstantReceiver.new,
                Strategies::OrmChain.new(table),
                Strategies::KnownVariable.new
              ]
              strategies << Strategies::ObservedAtRuntime.new(table, traced_types) if traced_types
              new(strategies)
            end

            def initialize(strategies)
              @strategies = strategies.freeze
            end

            # Yields each PROVEN type for the receiver, strongest evidence first,
            # and stops as soon as the block returns non-nil — so a later
            # strategy is consulted only when an earlier type led nowhere.
            # @return [Object, nil] the block's first non-nil result
            def first_resolved(ctx)
              @strategies.each do |strategy|
                type = strategy.type_of(ctx) or next
                result = yield(type)
                return result if result
              end
              nil
            end
          end
        end
      end
    end
  end
end
