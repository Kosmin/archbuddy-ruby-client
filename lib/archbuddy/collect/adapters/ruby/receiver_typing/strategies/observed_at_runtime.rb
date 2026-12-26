# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # A receiver whose type was OBSERVED RUNNING (`archbuddy trace`).
            #
            # `purchase.recompute!` where `purchase` is `delegate ..., to:
            # :context`. Nothing static reaches this: the receiver's value came
            # out of an instance hash a caller in another file filled in, so
            # there is no method to find, no owner to look up and no bytecode to
            # read. An execution can see it and nothing else can.
            #
            # LAST IN THE REGISTRY, deliberately. A trace is weaker evidence than
            # parsed source — partial (it saw only what ran) and
            # non-deterministic (it varies with inputs) — so every strategy that
            # can answer from source is asked first.
            #
            # ONLY WHEN THE OBSERVATION IS UNAMBIGUOUS. If two flows put
            # different types under one key the union is the true answer, and
            # `return_type_at` returns nil rather than the popular one; a
            # majority vote over runtime samples would be a fabrication wearing a
            # measurement's clothes.
            #
            # JOINED ON AN ADDRESS, never on a name. The trace records the
            # app-side frame that reached into the bag — for a delegate, its own
            # generated method at the `delegate` line — which is the same
            # (rel_file, line, name) triple the symbol table holds. So this asks
            # "what did THIS method return", not "what does something called
            # `purchase` usually return".
            #
            # Three exact steps, each of which declines rather than guesses:
            #   1. the receiver must be a BARE receiverless call — `purchase.x`,
            #      not `a.b.c`. A deeper expression has no single address to look
            #      up, and inventing one is the failure mode this avoids.
            #   2. that receiver must resolve to a method we PARSED, so we have
            #      its address. The ancestor walk is reused, so an inherited or
            #      mixed-in receiver works too.
            #   3. the trace must have seen that address return exactly ONE class.
            class ObservedAtRuntime
              def initialize(table, traced_types)
                @table = table
                @traced_types = traced_types
              end

              def type_of(ctx)
                fq = observed_fq(ctx) or return nil

                ReceiverType.new(fq: fq, lookup: :inherited_instance, via: :traced_receiver,
                                 exact: true, evidence: :observed)
              rescue StandardError
                # A trace is an enrichment like reflection: learn nothing here
                # rather than fail a collection that would otherwise succeed.
                nil
              end

              private

              def observed_fq(ctx)
                rcv = ctx.receiver
                return nil unless rcv.is_a?(Prism::CallNode) && rcv.receiver.nil? &&
                                  rcv.arguments.nil? && rcv.block.nil?
                return nil unless ctx.enclosing_class

                rcv_name = rcv.name.to_s
                rcv_fq   = @table.ancestor_method_fq(ctx.enclosing_class, rcv_name) or return nil
                entry    = @table.method_for(rcv_fq) or return nil
                return nil if entry.rel_file.nil? || entry.line.nil?

                @traced_types.return_type_at(entry.rel_file, entry.line, rcv_name)
              end
            end
          end
        end
      end
    end
  end
end
