# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # `customer.notify` where `customer = order.customer` earlier in the
            # method: the type the assignment proved (LocalScope). A parameter
            # carries the type every caller proved (ParameterEvidence); a block
            # argument, or a variable the scope gave up on, proves nothing.
            class AssignedLocal
              def type_of(ctx)
                recv = ctx.receiver
                return nil unless recv.is_a?(Prism::LocalVariableReadNode) && ctx.locals

                ctx.locals[recv.name.to_s]
              end
            end
          end
        end
      end
    end
  end
end
