# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # `@gateway.charge` where the type of `@gateway` was recorded for
            # this class or a class it inherits from (Collect::TypeRecords):
            # written by an agent or a person, or observed in a test run.
            #
            # After every strategy that proves from source, because a record is
            # weaker evidence than a proof; the edges it yields say so.
            class RecordedInstanceVariable
              def initialize(table, records)
                @table = table
                @records = records
              end

              def type_of(ctx)
                recv = ctx.receiver
                return nil unless recv.is_a?(Prism::InstanceVariableReadNode) && ctx.enclosing_class

                name = recv.name.to_s
                lineage(ctx.enclosing_class).each do |fq|
                  record = @records.ivar(fq, name)
                  return ReceiverType.recorded(record, via: :recorded_type) if record
                end
                nil
              end

              private

              def lineage(fq)
                seen = []
                while fq && !seen.include?(fq) && seen.size < 32
                  seen << fq
                  fq = @table.hierarchy.parent(fq)
                end
                seen
              end
            end
          end
        end
      end
    end
  end
end
