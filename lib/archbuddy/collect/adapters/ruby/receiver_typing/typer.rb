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
          # types before reflected associations and the ORM verbs on them before
          # a chain of proven steps before a runtime observation.
          class Typer
            # @param table [SymbolTable]
            # @param dispatch [Dispatch] resolves a chain's steps
            # @param traced_types [#return_type_at, nil] nil when no trace ran
            # `records` (Collect::TypeRecords): types recorded rather than
            # proven — asked only after every proof, and labelled as such.
            def self.default(table:, dispatch:, traced_types: nil, records: nil)
              typer = nil
              type_of = ->(ctx) { typer.first_type(ctx) }
              chain = Strategies::ChainHop.new(
                type_of: type_of,
                resolve: ->(ctx, name) { typer.first_resolved(ctx) { |t| dispatch.resolve(t, name) } },
                returns: ReturnTypes.new(table, type_of: type_of, records: records)
              )
              strategies = [
                Strategies::EnclosingClass.new,
                Strategies::ConstantReceiver.new,
                Strategies::OrmChain.new(table),
                Strategies::KnownVariable.new,
                Strategies::AssignedLocal.new,
                Strategies::Association.new(table, type_of: type_of),
                Strategies::RelationVerb.new(table, type_of: type_of),
                chain
              ]
              strategies << Strategies::RecordedInstanceVariable.new(table, records) if records && !records.empty?
              strategies << Strategies::ObservedAtRuntime.new(table, traced_types) if traced_types
              typer = new(strategies)
            end

            def initialize(strategies)
              @strategies = strategies.freeze
            end

            # The first PROVEN type for the receiver, strongest evidence first.
            # @return [ReceiverType, nil]
            def first_type(ctx)
              @strategies.each do |strategy|
                type = strategy.type_of(ctx)
                return type if type
              end
              nil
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
