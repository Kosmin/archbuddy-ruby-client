# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # An ORM CHAIN rooted at a model constant.
            #
            #   Order.unscoped.find(id).recalculate_total
            #
            # Measured on a real service, that single unresolved call site
            # orphaned the costliest subtree in the codebase: 8.16e+11 paths,
            # 151,250x the entire SCORED production cost, invisible because
            # `Order#recalculate_total` had no in-edge. The job that calls it is
            # a rooted entrypoint; only the receiver was untypeable.
            #
            # WHY THIS IS A PROOF AND NOT INFERENCE. Every step is read from
            # declared vocabulary the profile owns: the root must be a class the
            # static table proves is ActiveRecord, and each hop must be an ORM
            # verb whose RETURN SHAPE the profile states. A verb the profile does
            # not describe ends the walk — `pluck`, `count`, `find_each` return
            # scalars and enumerators, so a chain through one of them is not the
            # model and declining is the only honest answer.
            #
            # THE STATE MACHINE IS THE WHOLE RULE:
            #   constant  -> :relation   (a model class is a relation source)
            #   :relation -> :relation    on a relation-returning verb
            #   :relation -> :record      on a record-returning verb
            #   :record   -> STOP         the next call is the one we resolve
            # A chain ending on :record is an instance of the model; one ending
            # on :relation is a relation of it, whose calls are ORM verbs or the
            # model's class methods and scopes (Dispatch#on_relation), never its
            # instance methods.
            class OrmChain
              def initialize(table)
                @table = table
              end

              def type_of(ctx)
                fq, state = chain_end(ctx.receiver)
                return nil unless fq

                ReceiverType.new(fq: fq, lookup: state == :record ? :inherited_instance : :relation,
                                 via: :orm_chain, exact: false)
              end

              private

              # Walks outermost-inward to collect the chain, then replays it from
              # the constant so the state machine reads in execution order.
              # @return [Array(String, Symbol), nil] the model and whether the
              #   chain ends on one record or still on a relation of it
              def chain_end(receiver)
                verbs = []
                node = receiver
                while node.is_a?(Prism::CallNode)
                  return nil unless node.block.nil?

                  verbs.unshift(node.name.to_s)
                  node = node.receiver
                end
                return nil unless verbs.any?

                const_fq = ReceiverShape.constant_fq(node) or return nil
                return nil unless @table.active_record_class?(const_fq)

                state = :relation
                verbs.each do |verb|
                  # A :record receiver followed by more calls is an instance
                  # chain we cannot follow (`find(id).account.name` needs the
                  # association's type, which is a different question). Decline
                  # rather than guess.
                  return nil unless state == :relation

                  if profile.orm_relation_verb?(verb)
                    state = :relation
                  elsif profile.orm_record_verb?(verb)
                    state = :record
                  else
                    return nil
                  end
                end
                [const_fq, state]
              end

              def profile
                @table.profile
              end
            end
          end
        end
      end
    end
  end
end
