# frozen_string_literal: true

module Archbuddy
  module Collect
    module Adapters
      module Ruby
        module ReceiverTyping
          module Strategies
            # An ORM verb on a relation the typer already proved:
            # `order.line_items.first` is a LineItem, `order.line_items.active`
            # is still a relation of LineItem.
            #
            # The verb's RETURN SHAPE comes from the profile's ORM vocabulary —
            # the same declared facts OrmChain walks from a constant. A verb the
            # profile does not describe (`pluck`, `count`, `each`) proves nothing.
            class RelationVerb
              # @param type_of [#call] ctx -> ReceiverType or nil
              def initialize(table, type_of:)
                @table = table
                @type_of = type_of
              end

              def type_of(ctx)
                hop = ctx.receiver
                return nil unless hop.is_a?(Prism::CallNode) && hop.block.nil?

                verb = hop.name.to_s
                record = profile.orm_record_verb?(verb)
                return nil unless record || profile.orm_relation_verb?(verb)

                relation = relation_type(ctx, hop) or return nil
                ReceiverType.new(fq: relation.fq, lookup: record ? :inherited_instance : :relation,
                                 via: :relation_verb, exact: false, self_bound: false,
                                 evidence: relation.evidence)
              end

              private

              def relation_type(ctx, hop)
                inner = ctx.dup
                inner.receiver = hop.receiver
                inner.name = hop.name
                inner.node = hop
                t = @type_of.call(inner)
                t if t&.lookup == :relation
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
