# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          # Which unknown type is in the way of an unresolved call, when one
          # recorded type would let it resolve:
          #
          #   customer.notify   `customer` a parameter      -> [:param, method, "customer"]
          #   gateway.charge    `gateway` a method we parse  -> [:returns, that method, nil]
          #   order.total.round `total` a method we parse    -> [:returns, that method, nil]
          #   @client.post      an instance variable         -> [:ivar, class, "@client"]
          #
          # Asked only for a call whose name some application method has: a
          # name nothing in the app defines resolves to a leaf however its
          # receiver is typed, so typing it changes no cost. The answers go to
          # Collect::TypeRecords, written by an agent or a test-run recorder.
          class TypeQuestions
            attr_reader :tally

            def initialize
              # [kind, owner, name] => { sites:, calls: { called name => n } }
              @tally = {}
            end

            # @param def_params [Array<String>] the enclosing method's parameters
            # @param resolve [#call] ctx -> Resolution, for a receiver that is a call
            # @param type_of [#call] ctx -> the receiver's proven type, or nil. A
            #   receiver already typed is not in the way: its call is unresolved
            #   for another reason (a database column, a library method).
            def observe(ctx, def_fq:, def_params:, resolve:, type_of:)
              table = ctx.table
              return unless table.respond_to?(:method_name?) && table.method_name?(ctx.name.to_s)
              return if type_of.call(ctx)

              key = key_for(ctx, def_fq, def_params, resolve) or return
              entry = (@tally[key] ||= { sites: 0, calls: Hash.new(0) })
              entry[:sites] += 1
              entry[:calls][ctx.name.to_s] += 1
            end

            private

            def key_for(ctx, def_fq, def_params, resolve)
              recv = ctx.receiver
              case recv
              when Prism::LocalVariableReadNode
                name = recv.name.to_s
                [:param, def_fq, name] if def_fq && def_params.include?(name) && ctx.locals&.[](name).nil?
              when Prism::InstanceVariableReadNode
                [:ivar, ctx.enclosing_class, recv.name.to_s] if ctx.enclosing_class
              when Prism::CallNode
                returning_method(ctx, recv, resolve)
              end
            end

            def returning_method(ctx, hop, resolve)
              return nil unless hop.block.nil?

              inner = ctx.dup
              inner.receiver = hop.receiver
              inner.name = hop.name
              inner.node = hop
              found = resolve.call(inner)
              return nil unless found&.action == :edge && ctx.table.methods[found.target_fq]&.source_digest

              [:returns, found.target_fq, nil]
            end
          end
        end
      end
    end
  end
end
