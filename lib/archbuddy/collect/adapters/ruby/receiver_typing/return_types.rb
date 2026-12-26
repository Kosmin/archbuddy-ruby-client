# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # What an app method returns, when the source proves it.
          #
          # The value a method returns has the type the typer can prove for its
          # returned expression (MethodEntry#returns): `Invoice.new` is an
          # Invoice, `Order.where(...).first` an Order, `helper.result` whatever
          # `result` returns. The same strategies that type a receiver type the
          # returned value, so a returned expression is proven by exactly the
          # rules a receiver is — no separate, weaker set.
          #
          # A method whose return cannot be proven gives nil. Typed lazily, when
          # a chain first asks, because only then is every class known.
          class ReturnTypes
            # @param type_of [#call] ctx -> ReceiverType or nil
            # `records` (Collect::TypeRecords, optional): a return type recorded
            # for a method whose source proves none.
            def initialize(table, type_of:, records: nil)
              @table = table
              @type_of = type_of
              @records = records
              @memo = {}
            end

            # @return [ReceiverType, nil]
            def type_of(method_fq)
              return @memo[method_fq] if @memo.key?(method_fq)

              @memo[method_fq] = nil # a method returning its own call proves nothing
              @memo[method_fq] = compute(method_fq)
            end

            private

            def compute(method_fq)
              m = @table.methods[method_fq] or return nil
              proven(m) || recorded(m)
            end

            def recorded(m)
              record = @records&.returns(m.fq_symbol, digest: m.source_digest) or return nil

              ReceiverType.recorded(record, via: :recorded_type)
            end

            def proven(m)
              expr = m.returns or return nil

              t = @type_of.call(
                RubyResolver::CallContext.new(name: nil, receiver: expr, enclosing_class: m.owner_fq,
                                              table: @table, node: expr, type_scope: nil)
              )
              t && as_returned(t)
            end

            # The returned value is not the caller's `self`, whatever the callee
            # called it. A class object or a relation keeps its lookup; an
            # instance is looked up through its ancestors, and may be a subclass
            # unless the proof says it is exactly this class.
            def as_returned(t)
              lookup = %i[class_object relation].include?(t.lookup) ? t.lookup : :inherited_instance
              ReceiverType.new(fq: t.fq, lookup: lookup, via: :chain_hop, exact: t.exact, self_bound: false,
                               evidence: t.evidence)
            end
          end
        end
      end
    end
  end
end
