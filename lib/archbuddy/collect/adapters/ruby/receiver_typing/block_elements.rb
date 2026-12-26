# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # The record a block receives when it iterates a relation:
          # `order.line_items.each { |item| item.refund }` makes `item` a
          # LineItem inside the block.
          #
          # Typed only when all three are proven:
          #   - the verb is one the profile says passes one record to its block
          #     (`each`, `map`, `find_each`, ...), and the call has a block;
          #   - the receiver is a proven relation of a model (an association
          #     collection, `Order.where(...)`, a local assigned one), or the
          #     bare model constant when the verb is itself an ORM method
          #     (`Order.find_each`);
          #   - the record lands in the block's first parameter, a plain name
          #     (`|item|`, `|item, index|`, or `_1`).
          # The record may be a subclass of the model, so the type is inexact.
          class BlockElements
            # @param type_of [#call] value node -> ReceiverType or nil
            def initialize(table, type_of:)
              @table = table
              @type_of = type_of
            end

            # @param call [Prism::CallNode]
            # @return [Hash{String => ReceiverType}] block parameter => type
            def seeds(call)
              block = call.block
              return {} unless block.is_a?(Prism::BlockNode) && call.receiver
              return {} unless profile.orm_element_verb?(call.name.to_s)

              name = first_parameter(block) or return {}
              fq, evidence = model_of_relation(call)
              return {} unless fq

              { name => ReceiverType.new(fq: fq, lookup: :inherited_instance, via: :block_element,
                                         exact: false, self_bound: false, evidence: evidence) }
            end

            private

            def first_parameter(block)
              case (params = block.parameters)
              when Prism::BlockParametersNode
                first = params.parameters&.requireds&.first
                first.name.to_s if first.is_a?(Prism::RequiredParameterNode)
              when Prism::NumberedParametersNode
                "_1"
              end
            end

            def model_of_relation(call)
              typed = @type_of.call(call.receiver)
              return [typed.fq, typed.evidence] if typed&.lookup == :relation

              fq = ReceiverShape.constant_fq(call.receiver) or return nil
              [fq, nil] if @table.active_record_class?(fq) && profile.orm_method?(call.name.to_s)
            end

            def profile
              @table.profile
            end
          end
        end
      end
    end
  end
end
