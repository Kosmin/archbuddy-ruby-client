# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # A receiver that is itself a call: `account.address`,
            # `order.builder.run`, `self.class.columns`.
            #
            # One step at a time, from proven facts only. The inner receiver is
            # typed by the whole typer (so any strategy, this one included, can
            # prove it); the step's method is then resolved on that type, and
            # the method's RETURN TYPE is the type of this receiver. `x.class`
            # is the class object of whatever `x` is. The first step that
            # cannot be proven ends the walk with nil — never a guess from the
            # method's name.
            class ChainHop
              # @param type_of [#call] ctx -> ReceiverType or nil
              # @param resolve [#call] (ctx, name) -> Resolution or nil
              # @param returns [ReturnTypes]
              def initialize(type_of:, resolve:, returns:)
                @type_of = type_of
                @resolve = resolve
                @returns = returns
              end

              def type_of(ctx)
                hop = ctx.receiver
                return nil unless hop.is_a?(Prism::CallNode)

                inner = ctx.dup
                inner.receiver = hop.receiver
                inner.name = hop.name
                inner.node = hop
                return class_of(inner) if class_call?(hop)

                found = @resolve.call(inner, hop.name.to_s)
                return nil unless found&.action == :edge

                returned = @returns.type_of(found.target_fq) or return nil
                evidence = Evidence.weakest(found.evidence, returned.evidence)
                evidence == returned.evidence ? returned : returned.dup.tap { |t| t.evidence = evidence }
              end

              private

              def class_call?(hop)
                hop.name == :class && hop.arguments.nil? && hop.block.nil?
              end

              # `x.class`: the class object of x's type. A class object's own
              # class is Class, which no app method is defined on.
              def class_of(inner)
                t = @type_of.call(inner)
                return nil if t.nil? || t.lookup == :class_object

                ReceiverType.new(fq: t.fq, lookup: :class_object, via: :class_of,
                                 exact: t.exact, self_bound: t.self_bound, evidence: t.evidence)
              end
            end
          end
        end
      end
    end
  end
end
