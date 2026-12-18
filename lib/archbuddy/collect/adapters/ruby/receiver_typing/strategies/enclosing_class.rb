# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # A receiverless or explicit-`self` call: the receiver IS the class
            # the call sits in. `tax` inside `Invoice#total` is a call on Invoice.
            class EnclosingClass
              def type_of(ctx)
                return nil unless ReceiverShape.self?(ctx.receiver) && ctx.enclosing_class

                ReceiverType.new(fq: ctx.enclosing_class, lookup: :enclosing_class, via: :self,
                                 exact: false, self_bound: true)
              end
            end
          end
        end
      end
    end
  end
end
