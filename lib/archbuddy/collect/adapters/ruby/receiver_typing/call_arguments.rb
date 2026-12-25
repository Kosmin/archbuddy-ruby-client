# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # What one call site passed, typed where the caller's code proves it.
          #
          #   positional => one entry per positional argument, or nil when a
          #                 splat or `...` makes the list unknowable
          #   keywords   => { "name" => entry } for a bare `key: value` list,
          #                 nil when the call passes none, :unknown after `**opts`
          #
          # Each entry is a ReceiverType, NIL_ARGUMENT for a literal `nil`, or
          # nil when nothing proves what the value is.
          class CallArguments
            NIL_ARGUMENT = :nil_argument

            attr_reader :positional, :keywords

            # @yieldparam value [Prism::Node] an argument expression
            # @yieldreturn [ReceiverType, nil] what the caller proves it is
            def self.of(call_node, &type_of)
              args = call_node.arguments&.arguments || []
              positional = []
              keywords = nil
              args.each do |arg|
                case arg
                when Prism::SplatNode, Prism::ForwardingArgumentsNode
                  positional = nil
                when Prism::KeywordHashNode
                  keywords = keywords_of(arg, &type_of)
                else
                  positional&.push(entry(arg, &type_of))
                end
              end
              new(positional, keywords)
            end

            def self.keywords_of(hash, &type_of)
              hash.elements.each_with_object({}) do |element, acc|
                return :unknown unless element.is_a?(Prism::AssocNode) && element.key.is_a?(Prism::SymbolNode)

                acc[element.key.unescaped] = entry(element.value, &type_of)
              end
            end

            def self.entry(value, &type_of)
              value.is_a?(Prism::NilNode) ? NIL_ARGUMENT : type_of.call(value)
            end

            def initialize(positional, keywords)
              @positional = positional
              @keywords = keywords
            end
          end
        end
      end
    end
  end
end
