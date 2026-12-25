# frozen_string_literal: true

require "set"

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # Method names that may be called from somewhere the resolution pass
          # never attributes to a caller, so their callers cannot all be seen:
          #
          #   - any name written as a symbol: `send(:x)`, `method(:x)`,
          #     `before_action :x`, `alias_method :y, :x`, `delegate :x`
          #   - the name of a method whose body calls `super`: the method of
          #     that name further up receives the overriding method's arguments
          #   - any word in a view template, which calls helpers we do not parse
          #
          # Over-inclusive on purpose: a name here only costs a parameter type.
          module UnseenCallers
            WORD = /[A-Za-z_][A-Za-z0-9_]*[?!]?/

            # @param asts [Enumerable<Prism::Node>] parsed source files
            # @param templates [Enumerable<String>] template file paths
            # @return [Set<String>]
            def self.names(asts, templates: [])
              scan = Scan.new
              asts.each { |ast| ast.accept(scan) }
              templates.each do |path|
                File.read(path, encoding: "UTF-8", invalid: :replace).scan(WORD) { |w| scan.names << w }
              rescue SystemCallError
                next
              end
              scan.names
            end

            class Scan < Prism::Visitor
              attr_reader :names

              def initialize
                @names = Set.new
                @defs = []
                super
              end

              def visit_symbol_node(node)
                @names << node.unescaped
                super
              end

              # `notify(customer: x)` names a key, not a method.
              def visit_assoc_node(node)
                return super unless node.key.is_a?(Prism::SymbolNode)

                node.value&.accept(self)
              end

              def visit_def_node(node)
                @defs.push(node.name.to_s)
                super
              ensure
                @defs.pop
              end

              def visit_super_node(node)
                @names << @defs.last if @defs.last
                super
              end

              def visit_forwarding_super_node(node)
                @names << @defs.last if @defs.last
                super
              end
            end
          end
        end
      end
    end
  end
end
