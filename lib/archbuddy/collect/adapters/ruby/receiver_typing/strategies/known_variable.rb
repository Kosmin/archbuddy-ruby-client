# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # A receiver whose type this method or class DECLARED, read from the
            # conservative intra-procedural type scope (L1). Every path returns
            # nil unless the type is provable:
            #   - inline `Const.new` / `Const::Path.new` chain → that constant
            #   - local variable (`x.foo`)          → ctx.type_scope["x"]
            #   - instance variable (`@svc.foo`)    → ctx.type_scope["@svc"]
            #   - bare memoized-accessor call (`svc.foo`) → ctx.type_scope["svc"]
            #     (the accessor-return map the resolution pass merges in)
            #   - anything else (parameter, block argument, unknown) → nil
            # Reads ctx.type_scope ONLY; never mutates it.
            class KnownVariable
              def type_of(ctx)
                fq = declared_fq(ctx) or return nil

                ReceiverType.new(fq: fq, lookup: :declared_instance, via: :typed,
                                 exact: true)
              end

              private

              def declared_fq(ctx)
                recv = ctx.receiver
                return ReceiverShape.constructor_constant_fq(recv) if ReceiverShape.constructor_chain?(recv)

                scope = ctx.type_scope
                return nil if scope.nil?

                # A call node WITH its own receiver has no scope key, so it
                # declines here.
                key = ReceiverShape.scope_key(recv)
                key && scope[key]
              end
            end
          end
        end
      end
    end
  end
end
