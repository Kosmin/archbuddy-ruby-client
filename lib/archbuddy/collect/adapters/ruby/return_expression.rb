# frozen_string_literal: true

require "prism"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        # The expression whose value a method body returns, or nil when that is
        # not ONE expression read off the source.
        #
        # Only the body's last statement, through the wrappers that pass a value
        # on unchanged: `@x ||= Const.new`, `x = expr`, `(expr)`. A body that
        # can return another VALUE early (`return other`), or a `rescue` or
        # `else` clause that can return one instead, has more than one exit, so it gives nil — the
        # caller then learns nothing rather than half the truth. A bare
        # `return`, `return nil`, or a `rescue` ending in nil or `raise` is no
        # other type: a call on nil runs no method at all.
        module ReturnExpression
          VALUE_WRAPPERS = [
            Prism::InstanceVariableOrWriteNode, Prism::InstanceVariableWriteNode,
            Prism::LocalVariableOrWriteNode, Prism::LocalVariableWriteNode
          ].freeze

          module_function

          # @param body [Prism::Node, nil] a def's body
          # @return [Prism::Node, nil]
          def of(body)
            return nil if body.nil? || returns_early?(body)

            unwrap(last_statement(body))
          end

          def last_statement(body)
            case body
            when Prism::BeginNode
              return nil if body.statements.nil? || body.else_clause || !rescues_return_nothing?(body.rescue_clause)

              last_statement(body.statements)
            when Prism::StatementsNode then body.body.last
            else body
            end
          end

          # Every `rescue` ends in nil or raises again, so none returns another
          # type. A missing rescue clause trivially qualifies.
          def rescues_return_nothing?(rescue_node)
            while rescue_node
              last = rescue_node.statements&.body&.last
              return false unless last.nil? || last.is_a?(Prism::NilNode) || reraises?(last)

              rescue_node = rescue_node.respond_to?(:subsequent) ? rescue_node.subsequent : rescue_node.consequent
            end
            true
          end

          def reraises?(node)
            node.is_a?(Prism::CallNode) && node.receiver.nil? && %i[raise fail].include?(node.name)
          end

          def unwrap(node)
            case node
            when *VALUE_WRAPPERS then unwrap(node.value)
            when Prism::ParenthesesNode then node.body && unwrap(last_statement(node.body))
            else node
            end
          end

          def returns_early?(node)
            return true if node.is_a?(Prism::ReturnNode) && !returns_nil?(node)

            node.compact_child_nodes.any? { |child| !child.is_a?(Prism::DefNode) && returns_early?(child) }
          end

          def returns_nil?(node)
            node.arguments.nil? || node.arguments.arguments.all?(Prism::NilNode)
          end
        end
      end
    end
  end
end
