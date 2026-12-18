# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # A literal constant receiver: `Invoice.find` / `Billing::Invoice.call`
            # / `::Billing::Invoice.call` is a call on the class object itself.
            class ConstantReceiver
              def type_of(ctx)
                fq = ReceiverShape.constant_fq(ctx.receiver) or return nil

                ReceiverType.new(fq: fq, lookup: :class_object, via: :const, exact: true)
              end
            end
          end
        end
      end
    end
  end
end
